// SPDX-License-Identifier: BSD-2-Clause
// IPC from user space (M02-1 §7): every status of the call operations that a
// program can reach, then calls raced against timeout, cancel and a domain's
// death, on however many cores there are. Exits 0 if all is well.
//
// The program launches itself again as the peers it kills.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define US UINT64_C(1000)
#define PEER_ENDPOINT ((enum vx_startup_type)100)

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("ipc-test: line %d failed", __LINE__);                                        \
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

// Reclaim runs behind the closes, a step at a time: wait for the domain's pages
// to come back down. A leak would keep them up.
static void settled(uint64_t pages)
{
    uint64_t end = now() + NEVER_MS * MS;
    struct vx_domain_status s = {};
    while (vx_domain_info(vx_self(), &s) == VX_OK && s.pages > pages && now() < end)
        vx_yield();
    if (s.pages > pages)
        vx_print("ipc-test: %u pages still charged", (unsigned)s.pages);
    EXPECT(s.pages <= pages);
}

static uint32_t next_random(uint32_t *seed)
{
    *seed = *seed * 1103515245u + 12345;
    return *seed >> 8;
}

static struct vx_msg word_msg(uint64_t word)
{
    return (struct vx_msg){.words = 1, .word = {word}};
}

static struct vx_msg handle_msg(uint64_t word, struct handle h)
{
    return (struct vx_msg){.words = 2, .handles = 1, .word = {word, h.value}};
}

static struct handle endpoint_new(void)
{
    struct handle e = {};
    EXPECT(vx_endpoint_create(&e) == VX_OK);
    return e;
}

static struct handle weaker(struct handle h, uint32_t rights)
{
    struct handle out = {};
    EXPECT(vx_duplicate(h, rights, &out) == VX_OK);
    return out;
}

// Raw, so that a test can pass what the wrappers would not.
static enum vx_status reply_raw(vx_handle token, const struct vx_msg *m)
{
    return vx_status_of(VX_SYS(reply, token, VX_PTR(m), 0, 0, 0, 0));
}

// ---- one thread ----

static void check_calls(void)
{
    struct handle e = endpoint_new(), signal = {}, badge = {}, p = {};
    EXPECT(vx_signal_create(&signal) == VX_OK);
    struct vx_msg m = word_msg(1), reply;
    VX_INCOMING(in);

    EXPECT(vx_recv(e, &in, 1, 0) == VX_WOULD_BLOCK);
    EXPECT(vx_recv(e, &in, now() + MS, 0) == VX_TIMED_OUT);
    EXPECT(vx_recv(signal, &in, 1, 0) == VX_BAD_HANDLE);
    EXPECT(vx_status_of(VX_SYS(recv, e.value, 16, 1, 0, 0, 0)) == VX_INVALID);
    struct handle call_only = weaker(e, VX_R_ENDPOINT_CALL);
    EXPECT(vx_recv(call_only, &in, 1, 0) == VX_NO_RIGHTS);
    struct handle reply_only = weaker(e, VX_R_ENDPOINT_REPLY);
    EXPECT(vx_ipc_call(reply_only, &m, &reply, 0, 0) == VX_NO_RIGHTS);
    EXPECT(vx_ipc_call(signal, &m, &reply, 0, 0) == VX_BAD_HANDLE);
    EXPECT(vx_ipc_call(e, &m, &reply, 1, 0) == VX_INVALID);
    EXPECT(vx_ipc_call(e, &m, (struct vx_msg *)16, 0, 0) == VX_INVALID);
    EXPECT(vx_ipc_call(e, &m, &reply, now() - MS, 0) == VX_TIMED_OUT);
    EXPECT(vx_ipc_call(e, &m, &reply, now() + MS, 0) == VX_TIMED_OUT);
    struct vx_msg bad = {.words = 33};
    EXPECT(vx_call_start(e, &bad, 0, &p) == VX_INVALID);
    bad = (struct vx_msg){.words = 1, .handles = 1}; // handle word 0
    EXPECT(vx_call_start(e, &bad, 0, &p) == VX_BAD_HANDLE);
    struct handle no_grant = weaker(signal, VX_R_SIGNAL_RAISE);
    bad = handle_msg(0, no_grant);
    EXPECT(vx_call_start(e, &bad, 0, &p) == VX_NO_RIGHTS);
    EXPECT(vx_call_start(e, &m, 1, &p) == VX_INVALID);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_WOULD_BLOCK); // nothing was sent

    // A call through a badge, a handle each way.
    EXPECT(vx_badge_create(e, 42, &badge) == VX_OK);
    EXPECT(vx_badge_create(call_only, 1, &p) == VX_NO_RIGHTS);
    EXPECT(vx_badge_create(signal, 1, &p) == VX_BAD_HANDLE);
    m = handle_msg(5, signal);
    EXPECT(vx_call_start(badge, &m, 0, &p) == VX_OK);
    EXPECT(vx_call_result(p, &reply) == VX_WOULD_BLOCK);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK);
    EXPECT(in.flags == VX_RECEIVED_BADGE && in.cookie == 42 && in.msg.word[0] == 5 &&
           in.token.value);
    struct handle got = {in.msg.word[1]};
    EXPECT(vx_signal_raise(got, 8) == VX_OK);
    uint64_t bits = 0;
    EXPECT(vx_signal_wait(signal, 8, 1, 0, &bits) == VX_OK && bits == 8);
    EXPECT(vx_token_held(in.token.value));
    bad = (struct vx_msg){.words = 33};
    EXPECT(vx_reply(&in.token, &bad) == VX_INVALID && in.token.value);
    m = handle_msg(6, got);
    vx_handle token = in.token.value;
    EXPECT(vx_reply(&in.token, &m) == VX_OK && !in.token.value);
    EXPECT(!vx_token_held(token));
    EXPECT(reply_raw(token, &m) == VX_BAD_HANDLE);
    EXPECT(vx_call_result(p, &reply) == VX_OK && reply.word[0] == 6 && reply.word[1]);
    struct handle back = {reply.word[1]};
    EXPECT(vx_close(&back) == VX_OK);
    EXPECT(vx_close(&got) == VX_OK);
    EXPECT(vx_call_result(p, &reply) == VX_REVOKED);
    EXPECT(vx_call_cancel(p) == VX_REVOKED);
    EXPECT(vx_close(&p) == VX_OK);
    EXPECT(vx_call_result(signal, &reply) == VX_BAD_HANDLE);
    EXPECT(vx_call_cancel(signal) == VX_BAD_HANDLE);

    // Canceled while taken: the server is told, and its reply refused.
    m = word_msg(7);
    EXPECT(vx_call_start(e, &m, 0, &p) == VX_OK);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK);
    token = in.token.value;
    EXPECT(vx_call_cancel(p) == VX_OK);
    EXPECT(vx_reply(&in.token, &m) == VX_REVOKED && !in.token.value);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK && in.flags == VX_RECEIVED_KERNEL &&
           in.msg.tag == VX_TAG_CALL_GONE && in.msg.word[0] == token);
    EXPECT(vx_call_result(p, &reply) == VX_CANCELED);
    EXPECT(vx_close(&p) == VX_OK);
    // The token dropped unanswered.
    EXPECT(vx_call_start(e, &m, 0, &p) == VX_OK);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK);
    EXPECT(vx_token_drop(&in.token) == VX_OK);
    EXPECT(vx_call_result(p, &reply) == VX_CANCELED);
    EXPECT(vx_close(&p) == VX_OK);

    // A Wait_Set sees the queue and the reply.
    struct handle set = {};
    EXPECT(vx_waitset_create(&set) == VX_OK);
    EXPECT(vx_waitset_watch(set, e, 1, 1, 0) == VX_OK);
    EXPECT(vx_call_start(e, &m, 0, &p) == VX_OK);
    EXPECT(vx_waitset_watch(set, p, 1, 2, 0) == VX_OK);
    struct vx_event events[4];
    uint64_t count = 0;
    EXPECT(vx_waitset_wait(set, events, 4, 1, 0, &count) == VX_OK && count == 1 &&
           events[0].cookie == 1);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK && vx_reply(&in.token, &m) == VX_OK);
    EXPECT(vx_waitset_wait(set, events, 4, 1, 0, &count) == VX_OK && count == 1 &&
           events[0].cookie == 2);
    EXPECT(vx_close(&p) == VX_OK);
    EXPECT(vx_close(&set) == VX_OK);

    // destroy, and what an ended badge and endpoint answer.
    EXPECT(vx_destroy(signal) == VX_NO_RIGHTS);
    struct handle minter = weaker(badge, VX_R_DESTROY), grantee = weaker(badge, VX_R_BADGE_CALL);
    EXPECT(vx_destroy(grantee) == VX_NO_RIGHTS);
    EXPECT(vx_destroy(minter) == VX_OK);
    EXPECT(vx_destroy(minter) == VX_REVOKED);
    EXPECT(vx_call_start(grantee, &m, 0, &p) == VX_REVOKED);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK && in.msg.tag == VX_TAG_BADGE_GONE && in.cookie == 42);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_WOULD_BLOCK);
    EXPECT(vx_call_start(e, &m, 0, &p) == VX_OK);
    EXPECT(vx_close(&e) == VX_OK);
    EXPECT(vx_close(&reply_only) == VX_OK);
    // Its destructor runs from a queue.
    enum vx_status status;
    while ((status = vx_call_result(p, &reply)) == VX_WOULD_BLOCK)
        vx_yield();
    EXPECT(status == VX_REVOKED);
    EXPECT(vx_ipc_call(call_only, &m, &reply, 0, 0) == VX_REVOKED);
    EXPECT(vx_destroy(minter) == VX_REVOKED);
    EXPECT(vx_close(&p) == VX_OK);
    EXPECT(vx_close(&minter) == VX_OK);
    EXPECT(vx_close(&grantee) == VX_OK);
    EXPECT(vx_close(&badge) == VX_OK);
    EXPECT(vx_close(&call_only) == VX_OK);
    EXPECT(vx_close(&no_grant) == VX_OK);
    EXPECT(vx_close(&signal) == VX_OK);
}

// A full table: LIMIT, and what is delivered without it.
static void check_full_table(void)
{
    static struct handle all[VX_HANDLES_MAX];
    struct handle e = endpoint_new(), signal = {}, p = {}, q = {};
    EXPECT(vx_signal_create(&signal) == VX_OK);
    struct vx_msg m = handle_msg(1, signal), reply;
    VX_INCOMING(in);
    EXPECT(vx_call_start(e, &m, 0, &p) == VX_OK);
    unsigned n = 0;
    enum vx_status status = VX_OK;
    while (n < VX_HANDLES_MAX && (status = vx_duplicate(signal, VX_R_GRANT, &all[n])) == VX_OK)
        n++;
    EXPECT(status == VX_LIMIT && n);
    EXPECT(vx_endpoint_create(&q) == VX_LIMIT);
    EXPECT(vx_badge_create(e, 1, &q) == VX_LIMIT);
    EXPECT(vx_call_start(e, &m, 0, &q) == VX_LIMIT);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_LIMIT); // the call stays
    EXPECT(vx_close(&all[--n]) == VX_OK);
    // Room for the token only.
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK);
    EXPECT(in.flags == VX_RECEIVED_HANDLES_LOST && in.msg.handles == 1 && !in.msg.word[1]);
    EXPECT(vx_reply(&in.token, &m) == VX_OK); // the token's slot is free again...
    EXPECT(vx_duplicate(signal, VX_R_GRANT, &all[n]) == VX_OK);
    n++;
    // ...and was taken: the reply's handle has none.
    EXPECT(vx_call_result(p, &reply) == VX_LIMIT);
    while (n)
        EXPECT(vx_close(&all[--n]) == VX_OK);
    EXPECT(vx_close(&p) == VX_OK);
    EXPECT(vx_close(&e) == VX_OK);
    EXPECT(vx_close(&signal) == VX_OK);
}

// Lets this core run what it has queued. Each sleep ends in a timer tick here,
// and a tick with reclaim queued runs a step of it: so many steps however slow
// the machine, where a span of time says nothing of how many.
static void let_reclaim(void)
{
    static uint32_t word = 1; // in .data: already paid for
    for (int i = 0; i < 100; i++)
        EXPECT(vx_addr_wait(&word, 1, now() + MS, 0, 0) == VX_TIMED_OUT);
}

static void check_budget(void)
{
    static struct handle memory[64], endpoint[VX_HANDLES_MAX];
    unsigned m = 0, n = 0;
    for (uint64_t pages = 4096; pages; pages /= 2) {
        while (m < 64 && vx_mem_create(pages, VX_MEM_EAGER, 0, &memory[m]) == VX_OK)
            m++;
    }
    // A refused fill gives its memory back from a queue, later: take that too,
    // until rounds with reclaim between find nothing. An endpoint is smaller than a
    // call, and its refusal leaves nothing to come back.
    enum vx_status status = VX_OK;
    for (unsigned quiet = 0; quiet < 4;) {
        unsigned before = n;
        while (n < VX_HANDLES_MAX && (status = vx_endpoint_create(&endpoint[n])) == VX_OK)
            n++;
        quiet = n == before ? quiet + 1 : 0;
        let_reclaim();
    }
    EXPECT(status == VX_BUDGET && n);
    struct vx_msg msg = word_msg(1);
    struct handle p = {};
    if (n)
        EXPECT(vx_call_start(endpoint[0], &msg, 0, &p) == VX_BUDGET);
    while (n)
        EXPECT(vx_close(&endpoint[--n]) == VX_OK);
    while (m)
        EXPECT(vx_close(&memory[--m]) == VX_OK);
    settled(1024);
}

// ---- cancel and the deadline against deliver and reply ----

enum { CLIENTS = 4, SERVERS = 2, ROUNDS = 400 };

struct race {
    struct handle endpoint, carried; // an endpoint whose REPLY travels
    struct vx_thread client[CLIENTS], server[SERVERS];
    _Atomic uint32_t running, replied, seen;
    _Atomic bool stop;
};

static struct race race;

static int client(void *arg)
{
    uint32_t seed = (uint32_t)(uintptr_t)arg * 7919 + 1;
    for (unsigned i = 0; i < ROUNDS; i++) {
        uint64_t value = (uint64_t)(uintptr_t)arg << 32 | i;
        struct vx_msg m = i & 1 ? handle_msg(value, race.carried) : word_msg(value), reply = {};
        uint32_t what = next_random(&seed);
        uint64_t deadline = what & 1 ? now() + what % 300 * US : 0;
        enum vx_status status;
        if (what & 2) {
            status = vx_ipc_call(race.endpoint, &m, &reply, deadline, 0);
        } else {
            struct handle p = {};
            status = vx_call_start(race.endpoint, &m, deadline, &p);
            EXPECT(status == VX_OK);
            if (status != VX_OK)
                continue;
            if (what & 4) {
                for (uint32_t k = what % 64; k; k--)
                    vx_yield();
                EXPECT(vx_call_cancel(p) == VX_OK);
            }
            while ((status = vx_call_result(p, &reply)) == VX_WOULD_BLOCK)
                vx_yield();
            EXPECT(vx_close(&p) == VX_OK);
        }
        EXPECT(status == VX_OK || status == VX_TIMED_OUT || status == VX_CANCELED);
        if (status == VX_OK) {
            EXPECT(reply.word[0] == value + 1);
            race.seen++;
        }
    }
    race.running--;
    return 0;
}

static int server(void *arg)
{
    (void)arg;
    uint32_t seed = 99;
    VX_INCOMING(in);
    while (!race.stop) {
        enum vx_status status = vx_recv(race.endpoint, &in, now() + 2 * MS, 0);
        if (status == VX_TIMED_OUT || status == VX_CANCELED)
            continue;
        EXPECT(status == VX_OK);
        if (status != VX_OK || !in.token.value)
            continue; // a call-gone notice
        if (in.msg.handles) {
            struct handle got = {in.msg.word[1]};
            EXPECT(vx_close(&got) == VX_OK);
        }
        for (uint32_t k = next_random(&seed) % 8; k; k--)
            vx_yield();
        struct vx_msg m = word_msg(in.msg.word[0] + 1);
        status = vx_reply(&in.token, &m);
        EXPECT((status == VX_OK || status == VX_REVOKED) && !in.token.value);
        if (status == VX_OK)
            race.replied++;
    }
    return 0;
}

static void check_races(void)
{
    race.endpoint = endpoint_new();
    race.carried = endpoint_new();
    struct handle probe = weaker(race.carried, VX_R_ENDPOINT_CALL);
    race.running = CLIENTS;
    for (unsigned i = 0; i < SERVERS; i++)
        EXPECT(vx_thread_spawn(&race.server[i], server, nullptr, nullptr) == VX_OK);
    for (unsigned i = 0; i < CLIENTS; i++) {
        EXPECT(vx_thread_spawn(&race.client[i], client, (void *)(uintptr_t)i, nullptr) == VX_OK);
    }
    // Cancels, at whatever each is doing.
    uint32_t seed = 5;
    while (race.running) {
        uint32_t what = next_random(&seed);
        struct handle t =
            what & 1 ? race.client[what % CLIENTS].handle : race.server[what % SERVERS].handle;
        EXPECT(vx_thread_cancel(t, 0) == VX_OK);
        for (uint32_t k = what % 32; k; k--)
            vx_yield();
    }
    for (unsigned i = 0; i < CLIENTS; i++)
        EXPECT(vx_thread_join(&race.client[i]) == 0);
    race.stop = true;
    for (unsigned i = 0; i < SERVERS; i++)
        EXPECT(vx_thread_join(&race.server[i]) == 0);
    // A server told OK means a caller that saw the reply, and the other way.
    EXPECT(race.replied == race.seen);
    vx_print("ipc-test: %u of %u raced calls replied", (unsigned)race.seen, CLIENTS * ROUNDS);
    // Every handle that travelled has been disposed of: the last REPLY ends it.
    EXPECT(vx_close(&race.endpoint) == VX_OK);
    EXPECT(vx_close(&race.carried) == VX_OK);
    struct vx_msg m = word_msg(0), reply;
    EXPECT(vx_ipc_call(probe, &m, &reply, now() + MS, 0) == VX_REVOKED);
    EXPECT(vx_close(&probe) == VX_OK);
}

// ---- a domain's death against deliver and reply ----

static const void *self_elf;
static size_t self_size;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT(vx_info(image, &info) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), image, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK);
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)at, info.a * VX_PAGE_SIZE, "ipc-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

static struct handle start_peer(const char *name, struct handle endpoint, uint32_t rights)
{
    const struct vx_grant_spec grant = {PEER_ENDPOINT, endpoint, rights};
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
        vx_print("ipc-test: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    return domain;
}

static void wait_dead(struct handle domain)
{
    struct vx_domain_status s;
    EXPECT(vx_wait_dead(domain, now() + NEVER_MS * MS, &s) == VX_OK && s.cause == VX_CAUSE_KILLED);
}

// The peer calls through a badge until it dies; this side serves it.
static void kill_clients(void)
{
    uint32_t seed = 11;
    unsigned served = 0, gone = 0;
    for (unsigned round = 0; round < 20; round++) {
        struct handle e = endpoint_new(), badge = {};
        EXPECT(vx_badge_create(e, round, &badge) == VX_OK);
        struct handle domain = start_peer("peer-client", badge, VX_R_BADGE_CALL);
        EXPECT(vx_close(&badge) == VX_OK); // the peer's is the last CALL
        VX_INCOMING(in);
        uint64_t kill_at = 0;
        bool killed = false, told = false;
        while (!told) {
            if (kill_at && !killed && now() >= kill_at) {
                EXPECT(vx_domain_kill(domain, 1) == VX_OK);
                killed = true;
            }
            enum vx_status status = vx_recv(e, &in, now() + 100 * US, 0);
            if (status == VX_TIMED_OUT)
                continue;
            EXPECT(status == VX_OK);
            if (status != VX_OK)
                break;
            if (in.flags & VX_RECEIVED_KERNEL) {
                told = in.msg.tag == VX_TAG_BADGE_GONE;
                EXPECT(told || in.msg.tag == VX_TAG_CALL_GONE);
                continue;
            }
            if (!kill_at)
                kill_at = now() + next_random(&seed) % 2000 * US;
            struct vx_msg m = word_msg(in.msg.word[0] + 1);
            status = vx_reply(&in.token, &m);
            EXPECT(status == VX_OK || status == VX_REVOKED);
            served += status == VX_OK;
            gone += status == VX_REVOKED;
        }
        EXPECT(told && killed);
        wait_dead(domain);
        // Nothing through the badge after its notice.
        for (;;) {
            enum vx_status status = vx_recv(e, &in, 1, 0);
            if (status != VX_OK)
                break;
            EXPECT(in.flags & VX_RECEIVED_KERNEL && in.msg.tag == VX_TAG_CALL_GONE);
        }
        EXPECT(vx_close(&domain) == VX_OK);
        EXPECT(vx_close(&e) == VX_OK);
    }
    vx_print("ipc-test: clients killed: %u replies, %u refused", served, gone);
}

struct reaper {
    struct handle domain;
    uint64_t after;
};

static int reap_later(void *arg)
{
    struct reaper *r = arg;
    struct handle never = {};
    uint64_t bits;
    EXPECT(vx_signal_create(&never) == VX_OK);
    EXPECT(vx_signal_wait(never, 1, now() + r->after, 0, &bits) == VX_TIMED_OUT);
    EXPECT(vx_close(&never) == VX_OK);
    EXPECT(vx_domain_kill(r->domain, 1) == VX_OK);
    return 0;
}

// The peer serves until it dies; this side calls it.
static void kill_servers(void)
{
    uint32_t seed = 23;
    unsigned replied = 0, canceled = 0;
    for (unsigned round = 0; round < 20; round++) {
        struct handle e = endpoint_new();
        struct reaper r = {start_peer("peer-server", e, VX_R_ENDPOINT_REPLY), 0};
        struct vx_msg m = word_msg(1), reply;
        // It is up once it answers.
        EXPECT(vx_ipc_call(e, &m, &reply, now() + NEVER_MS * MS, 0) == VX_OK);
        r.after = next_random(&seed) % 2000 * US + 1;
        struct vx_thread t;
        EXPECT(vx_thread_spawn(&t, reap_later, &r, nullptr) == VX_OK);
        for (;;) {
            enum vx_status status = vx_ipc_call(e, &m, &reply, now() + 50 * MS, 0);
            // Canceled: its token went with it. Timed out: nobody is left.
            EXPECT(status == VX_OK || status == VX_CANCELED || status == VX_TIMED_OUT);
            replied += status == VX_OK;
            canceled += status == VX_CANCELED;
            if (status != VX_OK)
                break;
            EXPECT(reply.word[0] == 2);
        }
        EXPECT(vx_thread_join(&t) == 0);
        wait_dead(r.domain);
        EXPECT(vx_close(&r.domain) == VX_OK);
        EXPECT(vx_close(&e) == VX_OK);
    }
    vx_print("ipc-test: servers killed: %u replies, %u canceled", replied, canceled);
}

// ---- the peers ----

static int peer_client(struct handle badge)
{
    struct vx_msg m = word_msg(1), reply;
    uint32_t seed = 3;
    for (;;) {
        uint32_t what = next_random(&seed);
        if (what & 1) {
            vx_ipc_call(badge, &m, &reply, what & 2 ? now() + what % 200 * US : 0, 0);
        } else {
            struct handle p = {};
            if (vx_call_start(badge, &m, 0, &p) != VX_OK)
                return 1;
            if (what & 4)
                vx_call_cancel(p);
            vx_close(&p);
        }
    }
}

static int peer_server(struct handle e)
{
    VX_INCOMING(in);
    for (;;) {
        enum vx_status status = vx_recv(e, &in, 0, 0);
        while (status == VX_OK) {
            if (!in.token.value)
                break;
            struct vx_msg m = word_msg(in.msg.word[0] + 1);
            status = vx_reply_recv(&in.token, &m, e, &in, 0, 0);
            if (status != VX_OK && in.token.value)
                return 1;
        }
    }
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "peer-client", 12))
        return peer_client(vx_startup_handle(PEER_ENDPOINT));
    if (name && !memcmp(name, "peer-server", 12))
        return peer_server(vx_startup_handle(PEER_ENDPOINT));
    check_calls();
    check_full_table();
    check_budget();
    check_races();
    find_self();
    kill_clients();
    kill_servers();
    settled(1024);
    return failures ? 1 : 0;
}
