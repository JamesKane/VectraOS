// SPDX-License-Identifier: BSD-2-Clause
// The M2 rows of the budget table (platform §5), reported and not judged: times
// under emulation mean nothing, and only hardware decides (F-platform-23).
// idle.wakeups is measured by userboot, once no test is running.
//
// The program launches itself again as the other side of what it times.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <ring/ring.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/lock.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline beyond the runner's own limit, which is the only watchdog.
#define NEVER_MS UINT64_C(3600000)
#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define RW (VX_MAP_READ | VX_MAP_WRITE)

#define PEER_ENDPOINT ((enum vx_startup_type)100)
#define PEER_MEMORY ((enum vx_startup_type)101)

enum { SLOT = 64, SLOTS = 512 };
#define RING_PAGES 9 // 384 + SLOT * SLOTS bytes, rounded up
#define RING_BYTES (RING_PAGES * PAGE)
#define END UINT64_MAX

static const struct ring_shape shape = {
    .slot_size = SLOT, .slot_count = SLOTS, .format = 0x62656e63};

// After the two rings: the doorbells the spinning peer would have rung.
struct shared {
    _Atomic uint64_t peer_rings;
};

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("bench: line %d failed", __LINE__);                                           \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static uint64_t hz(void)
{
    return ((const volatile struct vx_support *)VX_SUPPORT_PAGE)->counter_hz;
}

static uint64_t counter(void)
{
#if defined(__aarch64__)
    uint64_t c;
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(c));
    return c;
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    return (uint64_t)high << 32 | low;
#endif
}

static uint64_t ns_of(uint64_t ticks)
{
    return ticks / hz() * UINT64_C(1000000000) + ticks % hz() * UINT64_C(1000000000) / hz();
}

static uint64_t now(void)
{
    return ns_of(counter());
}

// What a spinning side does between looks. Under amd64's TCG it also lets the
// emulator run the other core.
static void relax(void)
{
#if defined(__aarch64__)
    __asm__ volatile("yield");
#else
    __asm__ volatile("pause");
#endif
}

static const void *self_elf;
static size_t self_size;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT(vx_info(image, &info) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), image, 0, info.a * PAGE, 0, VX_MAP_READ, &at) == VX_OK);
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)at, info.a * PAGE, "bench", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

static struct handle start_peer(const char *name, enum vx_startup_type type, struct handle h,
                                uint32_t rights)
{
    const struct vx_grant_spec grant = {type, h, rights};
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = name,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 32,
                                       .budget_pages = 1024,
                                       .grants = &grant,
                                       .grant_count = 1};
    struct handle domain = {};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    if (status != VX_OK)
        vx_print("bench: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    return domain;
}

static void stop_peer(struct handle *domain)
{
    EXPECT(vx_domain_kill(*domain, 0) == VX_OK);
    struct vx_domain_status s;
    while (vx_domain_info(*domain, &s) == VX_OK && s.cause == VX_CAUSE_LIVE)
        vx_yield();
    EXPECT(vx_close(domain) == VX_OK);
}

// ---- kernel.ipc_rtt ----

static int peer_server(void)
{
    struct handle e = vx_startup_handle(PEER_ENDPOINT);
    VX_INCOMING(in);
    enum vx_status status = vx_recv(e, &in, 0, 0);
    while (status == VX_OK && in.token.value) {
        struct vx_msg m = {.words = 1, .word = {in.msg.word[0] + 1}};
        status = vx_reply_recv(&in.token, &m, e, &in, 0, 0);
    }
    return 1; // it is killed before it gets here
}

// A call of one word to a server in another domain and its reply, placed where
// the scheduler puts them. The mean of the best of eight rounds.
static void bench_ipc(void)
{
    enum { ROUNDS = 8, CALLS = 1000 };
    struct handle e = {};
    EXPECT(vx_endpoint_create(&e) == VX_OK);
    struct handle domain = start_peer("peer-server", PEER_ENDPOINT, e, VX_R_ENDPOINT_REPLY);
    struct vx_msg m = {.words = 1}, reply;
    EXPECT(vx_ipc_call(e, &m, &reply, now() + NEVER_MS * MS, 0) == VX_OK); // it is up
    uint64_t best = UINT64_MAX;
    for (unsigned round = 0; round < ROUNDS; round++) {
        uint64_t bad = 0, begin = counter();
        for (unsigned i = 0; i < CALLS; i++) {
            m.word[0] = i;
            bad += vx_ipc_call(e, &m, &reply, 0, 0) != VX_OK || reply.word[0] != i + 1;
        }
        uint64_t took = counter() - begin;
        best = took < best ? took : best;
        EXPECT(!bad);
    }
    vx_print("vx-bench: kernel.ipc_rtt %llu ns", (unsigned long long)(ns_of(best) / CALLS));
    stop_peer(&domain);
    EXPECT(vx_close(&e) == VX_OK);
}

// ---- kernel.cross_core_wake ----

enum { WAKES = 500 };

static struct {
    struct handle signal;
    _Atomic uint64_t at, seen; // when the last wake ran, and how many have
} waking;

static int sleeper(void *unused)
{
    (void)unused;
    for (unsigned i = 0; i < WAKES; i++) {
        uint64_t bits = 0;
        if (vx_signal_wait(waking.signal, 1, 0, 0, &bits) != VX_OK)
            return 1;
        atomic_store(&waking.at, counter());
        atomic_store(&waking.seen, i + 1);
    }
    return 0;
}

static void sort(uint64_t *v, unsigned n)
{
    for (unsigned i = 1; i < n; i++) {
        uint64_t x = v[i];
        unsigned k = i;
        for (; k && v[k - 1] > x; k--)
            v[k] = v[k - 1];
        v[k] = x;
    }
}

// From a Signal's raise to the woken thread reading the counter. The raiser
// never leaves its core, so the other thread is on another one, which has been
// given 50 us to go idle. The median.
static void bench_wake(void)
{
    static uint64_t took[WAKES];
    EXPECT(vx_signal_create(&waking.signal) == VX_OK);
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, sleeper, nullptr, nullptr) == VX_OK);
    uint64_t pause = hz() / 20000;
    for (unsigned i = 0; i < WAKES; i++) {
        struct vx_thread_status s = {};
        while (vx_thread_info(t.handle, &s) == VX_OK && s.state != VX_THREAD_BLOCKED)
            relax();
        for (uint64_t end = counter() + pause; counter() < end;)
            relax();
        uint64_t begin = counter();
        EXPECT(vx_signal_raise(waking.signal, 1) == VX_OK);
        while (atomic_load(&waking.seen) != i + 1)
            relax();
        took[i] = atomic_load(&waking.at) - begin;
    }
    EXPECT(vx_thread_join(&t) == 0);
    EXPECT(vx_close(&waking.signal) == VX_OK);
    sort(took, WAKES);
    vx_print("vx-bench: kernel.cross_core_wake %llu ns",
             (unsigned long long)ns_of(took[WAKES / 2]));
}

// ---- ring.rtt_spinning and ring.throughput ----

static uint8_t *map_rings(struct handle memory)
{
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), memory, 0, 2 * RING_BYTES + PAGE, 0, RW, &at) == VX_OK);
    return (uint8_t *)(uintptr_t)at;
}

// One word out on `r`, spinning while it is full. Counts doorbells that would
// have been rung.
static void spin_send(struct ring *r, uint64_t word, uint64_t *rings)
{
    uint64_t *slot;
    while (!(slot = ring_produce(r)))
        relax();
    *slot = word;
    bool ring_peer;
    ring_publish(r, &ring_peer);
    *rings += ring_peer;
}

static uint64_t spin_receive(struct ring *r, uint64_t *rings)
{
    const uint64_t *slot;
    while (!(slot = ring_consume(r)))
        relax();
    uint64_t word = *slot;
    bool ring_peer;
    ring_release(r, &ring_peer);
    *rings += ring_peer;
    return word;
}

// Echoes, or takes everything up to END and then says how much it took.
static int peer_ring(bool echo)
{
    uint8_t *base = map_rings(vx_startup_handle(PEER_MEMORY));
    struct shared *shared = (void *)(base + 2 * RING_BYTES);
    struct ring in, out;
    if (!ring_attach(&in, base, RING_BYTES, &shape, RING_CONSUMER) ||
        !ring_attach(&out, base + RING_BYTES, RING_BYTES, &shape, RING_PRODUCER))
        return 2;
    uint64_t rings = 0, taken = 0;
    for (;;) {
        uint64_t word = spin_receive(&in, &rings);
        if (echo) {
            spin_send(&out, word, &rings);
        } else if (word == END) {
            spin_send(&out, taken, &rings);
        } else {
            taken++;
        }
        atomic_store(&shared->peer_rings, rings);
    }
}

struct pair {
    struct handle memory, domain;
    uint8_t *base;
    struct ring out, in;
};

static void pair_open(struct pair *p, const char *name)
{
    EXPECT(vx_mem_create(2 * RING_PAGES + 1, 0, 0, &p->memory) == VX_OK);
    p->base = map_rings(p->memory);
    ring_create(p->base, &shape);
    ring_create(p->base + RING_BYTES, &shape);
    EXPECT(ring_attach(&p->out, p->base, RING_BYTES, &shape, RING_PRODUCER));
    EXPECT(ring_attach(&p->in, p->base + RING_BYTES, RING_BYTES, &shape, RING_CONSUMER));
    p->domain =
        start_peer(name, PEER_MEMORY, p->memory, VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE);
}

static void pair_close(struct pair *p)
{
    stop_peer(&p->domain);
    EXPECT(vx_unmap(vx_self(), (uintptr_t)p->base, 2 * RING_BYTES + PAGE) == VX_OK);
    EXPECT(vx_close(&p->memory) == VX_OK);
}

// A slot there and one back, both sides spinning, in two domains. The mean of
// the best round of 100; rounds go on for 500 ms.
static void bench_ring_rtt(void)
{
    enum { TRIPS = 100 };
    struct pair p;
    pair_open(&p, "peer-echo");
    uint64_t rings = 0, best = UINT64_MAX;
    spin_send(&p.out, 0, &rings); // it is up
    EXPECT(spin_receive(&p.in, &rings) == 0);
    for (uint64_t stop = counter() + hz() / 2; counter() < stop;) {
        uint64_t bad = 0, begin = counter();
        for (uint64_t i = 0; i < TRIPS; i++) {
            spin_send(&p.out, i, &rings);
            bad += spin_receive(&p.in, &rings) != i;
        }
        uint64_t took = counter() - begin;
        best = took < best ? took : best;
        EXPECT(!bad);
    }
    rings += atomic_load(&((struct shared *)(void *)(p.base + 2 * RING_BYTES))->peer_rings);
    vx_print("vx-bench: ring.rtt_spinning %llu ns, %llu doorbells",
             (unsigned long long)(ns_of(best) / TRIPS), (unsigned long long)rings);
    pair_close(&p);
}

// 64-byte slots one way, both sides spinning, for 500 ms: from the first sent
// to the other side saying it has the last.
static void bench_ring_throughput(void)
{
    struct pair p;
    pair_open(&p, "peer-sink");
    uint64_t rings = 0, sent = 0;
    spin_send(&p.out, END, &rings); // it is up
    EXPECT(spin_receive(&p.in, &rings) == 0);
    uint64_t begin = counter(), stop = begin + hz() / 2;
    while (counter() < stop) {
        for (unsigned i = 0; i < SLOTS; i++)
            spin_send(&p.out, sent++, &rings);
    }
    spin_send(&p.out, END, &rings);
    EXPECT(spin_receive(&p.in, &rings) == sent);
    uint64_t ns = ns_of(counter() - begin);
    vx_print("vx-bench: ring.throughput %llu slots/s",
             (unsigned long long)(sent * UINT64_C(1000000) / (ns / 1000)));
    pair_close(&p);
}

// ---- lock.uncontended_calls ----

static struct vx_mutex mutex;

static int contender(void *unused)
{
    (void)unused;
    vx_mutex_lock(&mutex);
    vx_mutex_unlock(&mutex);
    return 0;
}

// System calls made by 100,000 takes and leaves of a free lock, and 1,000
// allocations from the heap, which has one: as the locks count their own.
static void bench_lock(void)
{
    uint64_t before = vx_mutex_calls;
    for (unsigned i = 0; i < 100000; i++) {
        vx_mutex_lock(&mutex);
        vx_mutex_unlock(&mutex);
    }
    for (unsigned i = 0; i < 1000; i++)
        vx_free(vx_alloc(64));
    uint64_t calls = vx_mutex_calls - before;
    vx_print("vx-bench: lock.uncontended_calls %llu calls", (unsigned long long)calls);
    EXPECT(!calls);
    // The counter is not dead: a waiter sleeps, and is woken.
    before = vx_mutex_calls;
    vx_mutex_lock(&mutex);
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, contender, nullptr, nullptr) == VX_OK);
    struct vx_thread_status s = {};
    while (vx_thread_info(t.handle, &s) == VX_OK && s.state != VX_THREAD_BLOCKED)
        vx_yield();
    vx_mutex_unlock(&mutex);
    EXPECT(vx_thread_join(&t) == 0);
    EXPECT(vx_mutex_calls - before >= 2);
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "peer-server", 12))
        return peer_server();
    if (name && !memcmp(name, "peer-echo", 10))
        return peer_ring(true);
    if (name && !memcmp(name, "peer-sink", 10))
        return peer_ring(false);
    find_self();
    bench_lock();
    bench_ipc();
    bench_wake();
    bench_ring_rtt();
    bench_ring_throughput();
    return failures ? 1 : 0;
}
