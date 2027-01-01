// SPDX-License-Identifier: BSD-2-Clause
// Rings (M2 exit criteria, kernel §3.11): between two threads of this domain on
// an address wait, and between two domains on Doorbells, both ways, with a peer
// killed while traffic flows and while this side sleeps. Exits 0 if all is well.
//
// The program launches itself again as the peers.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <ringbell/ringbell.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define RING_AT(i) ((i) * PAGE) // two rings, a page each: requests and replies

#define PEER_MEMORY ((enum vx_startup_type)100)
#define PEER_SIGNAL ((enum vx_startup_type)101)
#define PEER_BELL ((enum vx_startup_type)102)

#define QUIT UINT64_MAX        // answered, then the peer exits
#define BREAK (UINT64_MAX - 1) // the peer damages its ring

enum { MESSAGES = 4000, ROUNDS = 8 };

struct message {
    uint64_t number, value;
};

static const struct ring_shape shape = {
    .slot_size = sizeof(struct message), .slot_count = 64, .format = 0x74657374};

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("ring-test: line %d failed", __LINE__);                                       \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static uint64_t now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

static uint8_t *map_shared(struct handle memory)
{
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), memory, 0, 2 * PAGE, 0, RW, &at) == VX_OK);
    return (uint8_t *)(uintptr_t)at;
}

static bool send(struct ringbell *b, struct ring *r, uint64_t number, uint64_t value)
{
    struct message *slot = ring_produce(r);
    if (!slot)
        return false;
    *slot = (struct message){number, value};
    bool ring_peer;
    ring_publish(r, &ring_peer);
    ringbell_notify(b, ring_peer);
    return true;
}

static bool receive(struct ringbell *b, struct ring *r, struct message *out)
{
    const struct message *slot = ring_consume(r);
    if (!slot)
        return false;
    *out = *slot;
    bool ring_peer;
    ring_release(r, &ring_peer);
    ringbell_notify(b, ring_peer);
    return true;
}

// ---- the peer: every request comes back with its value plus one ----

static int peer(void)
{
    struct ringbell b = {.signal = vx_startup_handle(PEER_SIGNAL),
                         .bell = vx_startup_handle(PEER_BELL)};
    uint8_t *base = map_shared(vx_startup_handle(PEER_MEMORY));
    struct ring in, out;
    if (!ring_attach(&in, base + RING_AT(0), PAGE, &shape, RING_CONSUMER) ||
        !ring_attach(&out, base + RING_AT(1), PAGE, &shape, RING_PRODUCER))
        return 2;
    struct message m = {};
    bool held = false;
    for (;;) {
        if (!held)
            held = receive(&b, &in, &m);
        if (held && m.number == BREAK) {
            // A producer cursor that claims more than the ring holds.
            atomic_store((_Atomic uint64_t *)(void *)(base + RING_AT(1)), UINT64_C(1) << 40);
            vx_doorbell_ring(b.bell);
            held = false;
            continue;
        }
        if (held && send(&b, &out, m.number, m.value + 1)) {
            held = false;
            if (m.number == QUIT)
                return 0;
            continue;
        }
        struct ring *wait = held ? &out : &in;
        enum vx_status status = ringbell_wait(&b, &wait, 1, 0);
        if (status == VX_REVOKED)
            return 0; // the maker closed its Doorbell
        if (status != VX_OK)
            return 3;
    }
}

// ---- the maker ----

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
    EXPECT(bootimg_find((const void *)at, info.a * PAGE, "ring-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

struct channel {
    struct handle domain, memory;
    struct ringbell bell;
    uint8_t *base;
    struct ring out, in; // requests and replies
};

static bool channel_open(struct channel *c)
{
    *c = (struct channel){};
    struct handle theirs = {}, to_us = {};
    EXPECT(vx_mem_create(2, 0, 0, &c->memory) == VX_OK);
    c->base = map_shared(c->memory);
    ring_create(c->base + RING_AT(0), &shape);
    ring_create(c->base + RING_AT(1), &shape);
    EXPECT(vx_signal_create(&c->bell.signal) == VX_OK);
    EXPECT(vx_signal_create(&theirs) == VX_OK);
    EXPECT(vx_doorbell_create(theirs, RINGBELL_RING, RINGBELL_GONE, &c->bell.bell) == VX_OK);
    EXPECT(vx_doorbell_create(c->bell.signal, RINGBELL_RING, RINGBELL_GONE, &to_us) == VX_OK);
    const struct vx_grant_spec grants[] = {
        {PEER_MEMORY, c->memory, VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE},
        {PEER_SIGNAL, theirs, VX_R_SIGNAL_WAIT},
        {PEER_BELL, to_us, VX_R_DOORBELL_RING},
    };
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = "ring-peer",
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 32,
                                       .budget_pages = 1024,
                                       .grants = grants,
                                       .grant_count = 3};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &c->domain, &why);
    if (status != VX_OK)
        vx_print("ring-test: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    // The peer's copies are the only ones: its death closes them.
    EXPECT(vx_close(&to_us) == VX_OK);
    EXPECT(vx_close(&theirs) == VX_OK);
    EXPECT(ring_attach(&c->out, c->base + RING_AT(0), PAGE, &shape, RING_PRODUCER));
    EXPECT(ring_attach(&c->in, c->base + RING_AT(1), PAGE, &shape, RING_CONSUMER));
    return status == VX_OK;
}

static void channel_close(struct channel *c, enum vx_cause cause)
{
    struct vx_domain_status s = {};
    uint64_t end = now() + NEVER_MS * MS;
    while (vx_domain_info(c->domain, &s) == VX_OK && s.cause == VX_CAUSE_LIVE && now() < end)
        vx_yield();
    EXPECT(s.cause == cause);
    EXPECT(cause != VX_CAUSE_EXIT || s.code == 0);
    EXPECT(vx_close(&c->domain) == VX_OK);
    if (c->bell.bell.value)
        EXPECT(vx_close(&c->bell.bell) == VX_OK);
    EXPECT(vx_close(&c->bell.signal) == VX_OK);
    EXPECT(vx_unmap(vx_self(), (uintptr_t)c->base, 2 * PAGE) == VX_OK);
    EXPECT(vx_close(&c->memory) == VX_OK);
}

// Requests go out and replies come back, in order, until all are back or the
// peer is gone. Kills the peer after `kill_after` replies, if that is not 0.
static enum vx_status exchange(struct channel *c, uint64_t count, uint64_t kill_after,
                               uint64_t *replied)
{
    uint64_t sent = 0, got = 0;
    enum vx_status status = VX_OK;
    bool killed = false;
    while (got < count && status == VX_OK) {
        bool moved = false;
        while (sent < count && send(&c->bell, &c->out, sent, sent * 3)) {
            sent++;
            moved = true;
        }
        struct message m;
        while (receive(&c->bell, &c->in, &m)) {
            EXPECT(m.number == got && m.value == got * 3 + 1);
            got++;
            moved = true;
        }
        if (kill_after && !killed && got >= kill_after) {
            EXPECT(vx_domain_kill(c->domain, 1) == VX_OK);
            killed = true;
        }
        if (!moved && got < count) {
            // Room to send is work only while there is something to send.
            struct ring *wait[2] = {&c->in, &c->out};
            status = ringbell_wait(&c->bell, wait, sent < count ? 2 : 1, now() + NEVER_MS * MS);
        }
    }
    *replied = got;
    return status;
}

static void check_both_ways(void)
{
    struct channel c;
    if (!channel_open(&c))
        return;
    uint64_t got = 0;
    EXPECT(exchange(&c, MESSAGES, 0, &got) == VX_OK && got == MESSAGES);
    struct ring *wait = &c.in;
    EXPECT(ringbell_wait(&c.bell, &wait, 1, now() + MS) == VX_TIMED_OUT);
    // Our Doorbell closing is what our death would be: it sees gone and exits.
    EXPECT(vx_close(&c.bell.bell) == VX_OK);
    channel_close(&c, VX_CAUSE_EXIT);
}

static void check_killed_busy(void)
{
    uint64_t least = UINT64_MAX, most = 0;
    for (unsigned round = 0; round < ROUNDS; round++) {
        struct channel c;
        if (!channel_open(&c))
            return;
        uint64_t got = 0, after = 1 + round * 137;
        EXPECT(exchange(&c, UINT64_MAX, after, &got) == VX_REVOKED);
        EXPECT(got >= after && c.bell.gone);
        least = got < least ? got : least;
        most = got > most ? got : most;
        channel_close(&c, VX_CAUSE_KILLED);
    }
    vx_print("ring-test: peers killed with traffic flowing, after %u to %u replies",
             (unsigned)least, (unsigned)most);
}

struct later {
    struct handle domain;
};

// Kills once the first thread is asleep, or about to be.
static int kill_later(void *arg)
{
    struct later *l = arg;
    struct handle never = {};
    uint64_t bits;
    EXPECT(vx_signal_create(&never) == VX_OK);
    EXPECT(vx_signal_wait(never, 1, now() + 20 * MS, 0, &bits) == VX_TIMED_OUT);
    EXPECT(vx_close(&never) == VX_OK);
    EXPECT(vx_domain_kill(l->domain, 1) == VX_OK);
    return 0;
}

static void check_killed_asleep(void)
{
    struct channel c;
    if (!channel_open(&c))
        return;
    uint64_t got = 0;
    EXPECT(exchange(&c, 3, 0, &got) == VX_OK && got == 3);
    struct later l = {c.domain};
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, kill_later, &l, nullptr) == VX_OK);
    struct ring *wait = &c.in;
    EXPECT(ringbell_wait(&c.bell, &wait, 1, now() + NEVER_MS * MS) == VX_REVOKED);
    EXPECT(vx_thread_join(&t) == 0);
    channel_close(&c, VX_CAUSE_KILLED);
}

// What the peer published before it went is still there to take.
static void check_drain(void)
{
    struct channel c;
    if (!channel_open(&c))
        return;
    for (uint64_t i = 0; i < 5; i++)
        EXPECT(send(&c.bell, &c.out, i, i));
    EXPECT(send(&c.bell, &c.out, QUIT, 7));
    struct vx_domain_status s = {};
    uint64_t end = now() + NEVER_MS * MS;
    while (vx_domain_info(c.domain, &s) == VX_OK && s.cause == VX_CAUSE_LIVE && now() < end)
        vx_yield();
    struct ring *wait = &c.in;
    for (uint64_t i = 0; i < 6; i++) {
        struct message m = {};
        EXPECT(ringbell_wait(&c.bell, &wait, 1, end) == VX_OK);
        EXPECT(receive(&c.bell, &c.in, &m));
        EXPECT(m.number == (i < 5 ? i : QUIT) && m.value == (i < 5 ? i + 1 : 8));
    }
    EXPECT(ringbell_wait(&c.bell, &wait, 1, end) == VX_REVOKED);
    channel_close(&c, VX_CAUSE_EXIT);
}

static void check_broken(void)
{
    struct channel c;
    if (!channel_open(&c))
        return;
    EXPECT(send(&c.bell, &c.out, BREAK, 0));
    struct ring *wait = &c.in;
    enum vx_status status;
    // A wake may find nothing yet; the damaged cursor is what ends it.
    while ((status = ringbell_wait(&c.bell, &wait, 1, now() + NEVER_MS * MS)) == VX_OK) {
        struct message m;
        if (receive(&c.bell, &c.in, &m))
            break;
    }
    EXPECT(status == VX_INVALID || (status == VX_OK && c.in.broken));
    EXPECT(!ring_consume(&c.in) && c.in.broken);
    EXPECT(vx_domain_kill(c.domain, 1) == VX_OK);
    channel_close(&c, VX_CAUSE_KILLED);
}

// ---- within one domain: the same ring on an address wait ----

struct local {
    uint8_t *base;
    struct ring producer, consumer;
    _Atomic uint32_t sleeps;
};

// The word each side sleeps on is the other's cursor (the producer's line is at
// 0, the consumer's at 128); whoever moves it wakes there.
static void sleep_on(struct local *l, struct ring *r)
{
    if (!ring_wait_begin(r))
        return;
    uint32_t expected;
    const void *word = ring_wait_word(r, &expected);
    enum vx_status status = vx_addr_wait(word, expected, now() + NEVER_MS * MS, 0, 0);
    EXPECT(status == VX_OK || status == VX_WOULD_BLOCK);
    l->sleeps++;
    ring_wait_end(r);
}

static int local_consumer(void *arg)
{
    struct local *l = arg;
    for (uint64_t got = 0; got < MESSAGES;) {
        const struct message *slot = ring_consume(&l->consumer);
        if (!slot) {
            sleep_on(l, &l->consumer);
            continue;
        }
        EXPECT(slot->number == got && slot->value == got * 5);
        got++;
        bool ring_peer;
        ring_release(&l->consumer, &ring_peer);
        if (ring_peer)
            EXPECT(vx_addr_wake(l->base + 128, 1, nullptr) == VX_OK);
    }
    return 0;
}

static void check_address_wait(void)
{
    struct handle memory = {};
    EXPECT(vx_mem_create(2, 0, 0, &memory) == VX_OK);
    struct local l = {.base = map_shared(memory)};
    ring_create(l.base, &shape);
    EXPECT(ring_attach(&l.producer, l.base, PAGE, &shape, RING_PRODUCER));
    EXPECT(ring_attach(&l.consumer, l.base, PAGE, &shape, RING_CONSUMER));
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, local_consumer, &l, nullptr) == VX_OK);
    for (uint64_t sent = 0; sent < MESSAGES;) {
        struct message *slot = ring_produce(&l.producer);
        if (!slot) {
            sleep_on(&l, &l.producer);
            continue;
        }
        *slot = (struct message){sent, sent * 5};
        sent++;
        bool ring_peer;
        ring_publish(&l.producer, &ring_peer);
        if (ring_peer)
            EXPECT(vx_addr_wake(l.base, 1, nullptr) == VX_OK);
    }
    EXPECT(vx_thread_join(&t) == 0);
    vx_print("ring-test: %u address waits for %u messages", (unsigned)l.sleeps, MESSAGES);
    EXPECT(vx_unmap(vx_self(), (uintptr_t)l.base, 2 * PAGE) == VX_OK);
    EXPECT(vx_close(&memory) == VX_OK);
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "ring-peer", 10))
        return peer();
    find_self();
    check_address_wait();
    check_both_ways();
    check_drain();
    check_killed_busy();
    check_killed_asleep();
    check_broken();
    return failures ? 1 : 0;
}
