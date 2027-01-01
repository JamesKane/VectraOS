// SPDX-License-Identifier: BSD-2-Clause
// The carriage between domains (system §3.3, §3.4; M3): calls in the words and
// in the halves, several in flight, a held call cancelled and dropped by the
// server, events, the dispatcher on both sides, a client killed, a peer that
// scribbles what it shares, and the server's death. Exits 0 if all is well.
//
// The program launches itself again as the server and the other clients.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <talk/server.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define PEER_ENDPOINT ((enum vx_startup_type)100)
#define PEER_BADGE ((enum vx_startup_type)101)

static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("session-test: line %d failed", __LINE__);                                    \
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

static uint64_t soon(void)
{
    return now() + NEVER_MS * MS;
}

static struct session_client client, other;
static uint8_t reply_data[WIRE_MAX] __attribute__((aligned(8)));
static struct wire_message reply = {.data = reply_data, .capacity = sizeof reply_data};
static uint8_t payload[TALK_MAX_BYTES];

static void connect(struct session_client *c, struct handle service)
{
    session_client_init(c, &(struct session_client_config){
                               .self = vx_self(), .service = service, .protocol = &talk_protocol});
}

static bool echo(struct session_client *c, size_t n)
{
    const struct talk_echo_reply *out;
    int32_t result = talk_echo(&c->wire, &(struct talk_echo_request){.bytes = {n, payload}}, &reply,
                               &out, soon());
    bool same = !result && out->bytes.count == n && !memcmp(out->bytes.data, payload, n);
    wire_message_release(&reply);
    return same;
}

static struct talk_tally tally(struct session_client *c)
{
    const struct talk_counts_reply *out;
    int32_t result = talk_counts(&c->wire, &reply, &out, soon());
    EXPECT(result == 0);
    return result ? (struct talk_tally){} : out->counts;
}

// The server hears of a death or a cancel on its own time.
static struct talk_tally settled(struct session_client *c, uint32_t gone, uint32_t sessions)
{
    struct talk_tally t;
    uint64_t end = soon();
    do {
        t = tally(c);
        if (t.gone >= gone && t.sessions >= sessions)
            break;
        vx_yield();
    } while (now() < end);
    return t;
}

static bool wait_start(struct session_client *c, uint32_t number, struct wire_call *call)
{
    return !talk_wait_start(&c->wire, &(struct talk_wait_request){.number = number}, soon(), call);
}

static int32_t wait_finish(struct session_client *c, struct wire_call *call, uint32_t *number)
{
    struct handle set = {};
    EXPECT(vx_waitset_create(&set) == VX_OK);
    int32_t result;
    const struct talk_wait_reply *out;
    while ((result = talk_wait_finish(&c->wire, call, &reply, &out)) == -(int32_t)VX_WOULD_BLOCK) {
        struct vx_event event;
        uint64_t count = 0;
        EXPECT(vx_waitset_watch(set, call->pending, 1, 1, 0) == VX_OK);
        if (vx_waitset_wait(set, &event, 1, soon(), 0, &count) != VX_OK)
            break;
    }
    if (!result && number)
        *number = out->number;
    vx_close(&set);
    return result;
}

// ---- the server ----

static int serve(void)
{
    static struct talk_server server;
    static struct dispatcher d;
    talk_server_init(&server, vx_self(), vx_startup_handle(PEER_ENDPOINT));
    for (uint32_t i = 0; i < 3; i++)
        talk_server_early(&server, i);
    if (dispatch_init(&d, &(struct dispatch_config){}) != VX_OK ||
        dispatch_server(&d, &server.carriage) < 0)
        return 2;
    return dispatch_run(&d) == VX_OK ? 0 : 3;
}

// ---- a client that holds a call until it is killed ----

static int hold(void)
{
    connect(&client, vx_startup_handle(PEER_BADGE));
    struct wire_call call;
    if (!wait_start(&client, 77, &call))
        return 2;
    uint32_t number;
    wait_finish(&client, &call, &number);
    return 3; // it is killed while it waits
}

// ---- a client that means harm ----

static uint64_t state = 0x9e3779b97f4a7c15;

static uint64_t random64(void)
{
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static void scribble(uint8_t *at, size_t length, unsigned words)
{
    volatile uint64_t *out = (void *)at;
    for (unsigned i = 0; i < words; i++)
        out[random64() % (length / 8)] = random64() % 2 ? random64() % 70000 : random64();
}

static int harm(void)
{
    static struct handle held[24];
    connect(&client, vx_startup_handle(PEER_BADGE));
    for (unsigned round = 0; round < 1500; round++) {
        if (session_client_attach(&client, soon()) != VX_OK)
            return 2;
        struct vx_msg m = {.tag = session_tag((uint32_t)(random64() % 5), random64() % 300),
                           .words = (uint32_t)(random64() % (VX_MSG_WORDS + 1))};
        for (uint32_t i = 0; i < m.words; i++)
            m.word[i] = random64();
        if (m.words >= 2 && random64() % 4) {
            m.word[0] = random64() % 2 ? 32768 : (random64() % 70000) << 32 | random64() % 70000;
            m.word[1] = (random64() % 70000) << 32 | random64() % 70000;
        }
        unsigned slot = (unsigned)(random64() % 24);
        if (held[slot].value)
            vx_close(&held[slot]);
        if (vx_call_start(client.session, &m, soon(), &held[slot]) != VX_OK)
            return 3;
        scribble(client.base, 2 * client.half, 16);
        if (random64() % 8 == 0)
            scribble(client.base + 2 * client.half, QUEUE_AREA, 8);
        if (random64() % 3 == 0)
            vx_call_cancel(held[slot]);
        else if (random64() % 2 == 0)
            vx_yield();
        if (random64() % 128 == 0) {
            for (unsigned i = 0; i < 24; i++) {
                if (held[i].value)
                    vx_close(&held[i]);
            }
            session_client_close(&client);
        }
    }
    return 0;
}

// ---- the first program ----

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
    EXPECT(bootimg_find((const void *)at, info.a * VX_PAGE_SIZE, "session-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

static struct handle spawn(const char *name, enum vx_startup_type type, struct handle handle,
                           uint32_t rights)
{
    struct handle domain = {};
    const struct vx_grant_spec grant = {type, handle, rights};
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = name,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 32,
                                       .budget_pages = 2048,
                                       .grants = &grant,
                                       .grant_count = 1};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    if (status != VX_OK)
        vx_print("session-test: launch %s: %s answered %u", name, why, status);
    EXPECT(status == VX_OK);
    return domain;
}

static struct handle badges[8];

static struct handle start_server(void)
{
    struct handle endpoint = {};
    EXPECT(vx_endpoint_create(&endpoint) == VX_OK);
    for (unsigned i = 0; i < 8; i++)
        EXPECT(vx_badge_create(endpoint, 100 + i, &badges[i]) == VX_OK);
    struct handle domain =
        spawn("talk-server", PEER_ENDPOINT, endpoint, VX_R_ENDPOINT_REPLY | VX_R_INSPECT);
    // The server's is then the only one that receives.
    EXPECT(vx_close(&endpoint) == VX_OK);
    return domain;
}

static void check_calls(void)
{
    for (size_t i = 0; i < sizeof payload; i++)
        payload[i] = (uint8_t)(i * 31);
    EXPECT(echo(&client, 0));
    EXPECT(echo(&client, 8));
    EXPECT(echo(&client, 216));
    EXPECT(echo(&client, 232));
    EXPECT(echo(&client, 4096));
    EXPECT(echo(&client, sizeof payload));

    struct handle signal = {}, copy = {};
    EXPECT(vx_signal_create(&signal) == VX_OK);
    EXPECT(vx_duplicate(signal, VX_R_GRANT | VX_R_SIGNAL_RAISE, &copy) == VX_OK);
    struct wire_handles send = {};
    struct talk_pass_request pass = {.thing = wire_put(&send, copy)};
    const struct talk_pass_reply *passed;
    EXPECT(talk_pass(&client.wire, &pass, &send, &reply, &passed, soon()) == 0);
    struct handle back = wire_take(&reply.handles, passed->thing);
    EXPECT(vx_signal_raise(back, 4) == VX_OK);
    uint64_t bits = 0;
    EXPECT(vx_signal_wait(signal, 4, 1, 0, &bits) == VX_OK && bits == 4);
    EXPECT(vx_close(&back) == VX_OK && vx_close(&signal) == VX_OK);
    wire_message_release(&reply);
    EXPECT(talk_note(&client.wire, &(struct talk_note_request){.text = {2, "hi"}}, soon()) == 0);
}

static void check_in_flight(void)
{
    struct wire_call call[4];
    for (uint32_t i = 0; i < 4; i++)
        EXPECT(wait_start(&client, i, &call[i]));
    // Answered out of order.
    for (uint32_t i = 4; i-- > 1;) {
        uint32_t number = 99;
        EXPECT(talk_release(&client.wire, &(struct talk_release_request){.number = i}, &reply,
                            soon()) == 0);
        EXPECT(wait_finish(&client, &call[i], &number) == 0 && number == i);
    }
    // The held one cancelled: the server is told, and drops it (M3 exit).
    struct talk_tally before = tally(&client);
    EXPECT(before.held == 1);
    wire_call_cancel(&client.wire, &call[0]);
    struct talk_tally after = settled(&client, before.gone + 1, 0);
    EXPECT(after.gone == before.gone + 1 && after.held == 0);
    vx_print("session-test: a held call cancelled and dropped by the server");
    // A deadline is a cancel too. It can pass before the server has the call,
    // which is then never held and never gone: the server's count of the waits
    // it was given says which.
    struct wire_call late;
    EXPECT(!talk_wait_start(&client.wire, &(struct talk_wait_request){.number = 5}, now() + 5 * MS,
                            &late));
    EXPECT(wait_finish(&client, &late, nullptr) == -(int32_t)VX_TIMED_OUT);
    uint32_t given = tally(&client).waits - before.waits;
    after = settled(&client, before.gone + 1 + given, 0);
    EXPECT(given <= 1 && after.gone == before.gone + 1 + given && after.held == 0);
}

// ---- the dispatcher, and events ----

struct heard {
    struct dispatcher d;
    uint32_t ticks, next, lost, level, gone, fired;
};

static void tick(void *ctx, const struct talk_tick_event *event)
{
    struct heard *h = ctx;
    EXPECT(event->number == h->next);
    h->next++;
    h->ticks++;
}

static void level(void *ctx, const struct talk_level_event *event)
{
    ((struct heard *)ctx)->level = event->value;
}

static const struct talk_event_ops heard_ops = {.tick = tick, .level = level};

static void on_event(void *ctx, struct queue_event *event)
{
    struct heard *h = ctx;
    if (event->kind == QUEUE_LOST) {
        h->lost++;
        h->next = 0;
    } else {
        EXPECT(session_client_event(&client, &heard_ops, h, event) == VX_OK);
    }
}

static void on_gone(void *ctx)
{
    ((struct heard *)ctx)->gone++;
}

static struct heard heard;

static void on_timer(struct dispatch_timer *t)
{
    (void)t;
    heard.fired++;
}

static void step_until(struct heard *h, const uint32_t *count, uint32_t target)
{
    uint64_t end = soon();
    while (*count < target && now() < end)
        dispatch_step(&h->d, end);
}

static void post(uint32_t edges, uint32_t states)
{
    EXPECT(talk_post(&client.wire, &(struct talk_post_request){.edges = edges, .states = states},
                     &reply, soon()) == 0);
}

static void check_events(void)
{
    struct heard *h = &heard;
    EXPECT(dispatch_init(&h->d, &(struct dispatch_config){}) == VX_OK);
    EXPECT(dispatch_events(&h->d, &client, on_event, on_gone, h) >= 0);
    // Queued before the session.
    step_until(h, &h->ticks, 3);
    EXPECT(h->ticks == 3);

    h->next = 0;
    post(10, 200);
    step_until(h, &h->ticks, 13);
    EXPECT(h->ticks == 13 && h->level == 199 && !h->lost);

    h->next = 0;
    post(300, 0);
    step_until(h, &h->lost, 1);
    EXPECT(h->lost == 1 && h->ticks == 13 + QUEUE_SLOTS - QUEUE_STATES - 1);

    static struct dispatch_timer timer;
    uint64_t start = now();
    dispatch_timer_arm(&h->d, &timer, start + 5 * MS, MS, on_timer);
    step_until(h, &h->fired, 1);
    EXPECT(h->fired == 1 && now() >= start + 5 * MS);
}

static void check_client_killed(void)
{
    struct talk_tally before = tally(&client);
    struct handle peer =
        spawn("talk-holder", PEER_BADGE, badges[2], VX_R_BADGE_CALL | VX_R_INSPECT);
    uint64_t end = soon();
    while (tally(&client).held == before.held && now() < end)
        vx_yield();
    EXPECT(tally(&client).held == before.held + 1);
    EXPECT(vx_domain_kill(peer, 1) == VX_OK);
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(peer, soon(), &s) == VX_OK && s.cause == VX_CAUSE_KILLED);
    EXPECT(vx_close(&peer) == VX_OK);
    // The parent's handle onto its badge is not the session's: that one died
    // with the peer, and the server hears both of the call and of the session.
    struct talk_tally after = settled(&client, before.gone + 1, before.sessions + 1);
    EXPECT(after.gone == before.gone + 1 && after.sessions == before.sessions + 1 &&
           after.held == before.held);
}

static void check_hostile(void)
{
    struct handle peer = spawn("talk-evil", PEER_BADGE, badges[3], VX_R_BADGE_CALL | VX_R_INSPECT);
    struct vx_domain_status s = {};
    unsigned rounds = 0;
    // An honest client goes on being served meanwhile.
    while (vx_wait_dead(peer, now() + MS, &s) == VX_TIMED_OUT && rounds < 20000) {
        EXPECT(echo(&client, 600));
        rounds++;
    }
    EXPECT(vx_wait_dead(peer, soon(), &s) == VX_OK && s.cause == VX_CAUSE_EXIT && s.code == 0);
    EXPECT(vx_close(&peer) == VX_OK);
    EXPECT(echo(&client, 4096));
    vx_print("session-test: served while a peer scribbled, %u calls", rounds);
}

static void check_ends(struct handle server)
{
    struct heard *h = &heard;
    // The server ends this client's session: it sees gone.
    struct wire_call call;
    EXPECT(wait_start(&client, 8, &call));
    EXPECT(talk_quit(&client.wire, &reply, soon()) == 0);
    step_until(h, &h->gone, 1);
    EXPECT(h->gone == 1 && session_client_gone(&client));
    EXPECT(wait_finish(&client, &call, nullptr) == -(int32_t)VX_CANCELED);
    EXPECT(!echo(&client, 8));
    session_client_close(&client);
    // And may attach again.
    EXPECT(echo(&client, 8));

    // The server dies with a call held.
    EXPECT(dispatch_events(&h->d, &client, on_event, on_gone, h) >= 0);
    EXPECT(wait_start(&client, 9, &call));
    EXPECT(tally(&client).held == 1);
    EXPECT(vx_domain_kill(server, 1) == VX_OK);
    step_until(h, &h->gone, 2);
    EXPECT(h->gone == 2);
    int32_t result = wait_finish(&client, &call, nullptr);
    EXPECT(result == -(int32_t)VX_CANCELED || result == -(int32_t)VX_REVOKED);
    EXPECT(!echo(&client, 8) && !echo(&other, 8));
    session_client_close(&client);
    session_client_close(&other);
    dispatch_close(&h->d);
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "talk-server", 12))
        return serve();
    if (name && !memcmp(name, "talk-holder", 12))
        return hold();
    if (name && !memcmp(name, "talk-evil", 10))
        return harm();
    find_self();
    struct handle server = start_server();
    connect(&client, badges[0]);
    connect(&other, badges[1]);
    EXPECT(session_client_attach(&client, soon()) == VX_OK);
    EXPECT(echo(&other, 8));
    check_calls();
    check_events();
    check_in_flight();
    check_client_killed();
    check_hostile();
    check_ends(server);
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(server, soon(), &s) == VX_OK && s.cause == VX_CAUSE_KILLED);
    EXPECT(vx_close(&server) == VX_OK);
    for (unsigned i = 0; i < 8; i++)
        EXPECT(vx_close(&badges[i]) == VX_OK);
    return failures ? 1 : 0;
}
