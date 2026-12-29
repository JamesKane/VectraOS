// SPDX-License-Identifier: BSD-2-Clause
// A hostile peer on both ends (M3, note M03-1): random calls and scribbled
// halves and queues at a server, random replies and a scribbled queue at a
// client. Beyond not reading or writing outside anything (the sanitizers), the
// server goes on serving an honest client, and nothing is leaked. The same
// rounds every time.
#include <string.h>
#include "common.h"

static uint64_t state = 0x9e3779b97f4a7c15;

static uint64_t random64(void)
{
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

static struct world world;

// Numbers that are near the interesting ones.
static uint64_t awkward(uint64_t half)
{
    uint64_t r = random64();
    switch (r % 8) {
    case 0:
        return 0;
    case 1:
        return (r >> 8) % 16 * 8;
    case 2:
        return half - (r >> 8) % 4 * 8;
    case 3:
        return half + (r >> 8) % 4 * 8;
    case 4:
        return UINT32_MAX - (r >> 8) % 16;
    case 5:
        return (r >> 8) % half;
    case 6:
        return WIRE_MAX + (r >> 8) % 3 * 8 - 8;
    default:
        return r >> 8;
    }
}

static void scribble(uint8_t *at, size_t length, unsigned words)
{
    for (unsigned i = 0; i < words; i++) {
        uint64_t value = random64() % 2 ? awkward(65536) : random64();
        memcpy(at + random64() % (length / 8) * 8, &value, 8);
    }
}

// A request made by the honest stubs' encoder, then damaged.
static size_t valid_request(uint8_t *out)
{
    static uint8_t data[512] __attribute__((aligned(8)));
    static uint8_t bytes[64];
    struct wire_message m = {.data = data, .capacity = sizeof data};
    const struct wire_method *method = &talk_methods[random64() % talk_protocol.method_count];
    struct talk_echo_request echo = {.bytes = {random64() % sizeof bytes, bytes}};
    struct talk_post_request post = {(uint32_t)(random64() % 100), (uint32_t)(random64() % 4)};
    struct talk_wait_request wait = {(uint32_t)(random64() % 4)};
    const void *value = method->request == &talk_echo_request_type   ? (const void *)&echo
                        : method->request == &talk_post_request_type ? (const void *)&post
                                                                     : (const void *)&wait;
    if (method->request == &talk_pass_request_type || method->request == &talk_note_request_type ||
        wire_encode(&m,
                    &(struct wire_header){.txid = method->one_way ? 0 : 1,
                                          .kind = WIRE_REQUEST,
                                          .ordinal = method->ordinal},
                    method->request, value, nullptr))
        return 0;
    memcpy(out, data, m.size);
    return m.size;
}

// Calls of any shape, on the session badge and on the endpoint.
static void attack_server(struct world *w, struct session_client *evil, struct handle *calls,
                          unsigned count)
{
    uint64_t half = evil->half;
    struct vx_msg m = {};
    uint32_t kind = (uint32_t)(random64() % 5);
    m.tag = session_tag(kind, awkward(256));
    m.words = (uint32_t)(random64() % (VX_MSG_WORDS + 1));
    for (uint32_t i = 0; i < m.words; i++)
        m.word[i] = random64();
    if (m.words > 2) {
        m.word[0] = awkward(half) << 32 | (uint32_t)awkward(half);
        if (random64() % 2)
            m.word[0] = (uint64_t)0 << 32 | 32768;
        m.word[1] = awkward(half) << 32 | (uint32_t)awkward(half);
    }
    static uint8_t request[512];
    size_t n = valid_request(request);
    if (n && random64() % 2) {
        for (uint64_t changes = random64() % 3; changes; changes--)
            request[random64() % n] ^= (uint8_t)(1u << random64() % 8);
        m.word[0] = random64() % 4 ? 32768 : m.word[0];
        if (random64() % 2 && n <= 224) {
            m.tag = session_tag(SESSION_INLINE, n);
            memcpy(&m.word[1], request, n);
            m.words = 1 + (uint32_t)n / 8;
        } else {
            m.tag = session_tag(SESSION_HALF, 0);
            memcpy(evil->base + 1024, request, n);
            m.words = 2;
            m.word[1] = (uint64_t)1024 << 32 | n;
        }
    }
    struct handle extra = {};
    if (random64() % 8 == 0 && m.words < VX_MSG_WORDS) {
        CHECK(vx_signal_create(&extra) == VX_OK);
        m.word[m.words++] = extra.value;
        m.handles = 1;
    }
    struct handle pending = {};
    struct handle to = random64() % 16 ? evil->session : w->endpoint;
    CHECK(vx_call_start(to, &m, 0, &pending) == VX_OK);
    if (extra.value)
        vx_close(&extra);
    // Its own halves and queue, while the server may be using them.
    if (random64() % 4 == 0)
        scribble(evil->base, 2 * half, 8);
    if (random64() % 16 == 0)
        scribble(evil->base + 2 * half, QUEUE_AREA, 1 + random64() % 6);
    if (random64() % 4 == 0)
        CHECK(vx_call_cancel(pending) == VX_OK);
    pump(w);
    // What is still held waits for a cancel, a release or the session's end.
    unsigned slot = (unsigned)(random64() % count);
    if (calls[slot].value)
        vx_close(&calls[slot]);
    struct vx_msg reply = {};
    if (vx_call_result(pending, &reply) == VX_WOULD_BLOCK) {
        calls[slot] = pending;
    } else {
        for (uint32_t i = 0; i < reply.handles; i++) {
            struct handle got = {reply.word[reply.words - reply.handles + i]};
            vx_close(&got);
        }
        vx_close(&pending);
    }
    pump(w);
}

static void test_server(void)
{
    struct world *w = &world;
    static struct session_client evil, honest;
    for (unsigned round = 0; round < 40; round++) {
        world_init(w);
        unsigned before = vx_fake_handles();
        struct handle first = badge_of(w, 1), second = badge_of(w, 2), calls[16] = {};
        connect(w, &evil, first, SESSION_HALF_DEFAULT);
        connect(w, &honest, second, 0);
        CHECK(session_client_attach(&honest, 0) == VX_OK);
        for (unsigned i = 0; i < 100; i++) {
            if (session_client_attach(&evil, 0) != VX_OK) {
                CHECK(false);
                break;
            }
            attack_server(w, &evil, calls, 16);
            // A session it lost, by breaking it: start over.
            if (session_client_gone(&evil) || random64() % 64 == 0) {
                session_client_close(&evil);
                pump(w);
            }
        }
        struct wire_message reply = reply_buffer();
        const struct talk_echo_reply *out;
        CHECK(talk_echo(&honest.wire, &(struct talk_echo_request){.bytes = {5, (void *)"still"}},
                        &reply, &out, 0) == 0 &&
              out->bytes.count == 5);
        wire_message_release(&reply);
        for (unsigned i = 0; i < 16; i++) {
            if (calls[i].value)
                vx_close(&calls[i]);
        }
        session_client_close(&evil);
        session_client_close(&honest);
        CHECK(vx_close(&first) == VX_OK && vx_close(&second) == VX_OK);
        pump(w);
        CHECK(w->server.counts.held == 0);
        CHECK(vx_fake_handles() == before);
    }
}

// Attach messages of any shape.
static void test_attach(void)
{
    struct world *w = &world;
    world_init(w);
    unsigned before = vx_fake_handles();
    for (unsigned i = 0; i < 2000; i++) {
        if (i % 500 == 499) {
            world_init(w);
            before = vx_fake_handles();
        }
        struct handle memory = {}, signal = {}, bell = {};
        uint64_t half = 4096u << random64() % 4;
        uint64_t pages = (2 * half + QUEUE_AREA) / 4096;
        uint32_t flags = VX_MEM_EAGER;
        if (random64() % 4 == 0)
            flags = (uint32_t)random64() % 16;
        if (random64() % 4 == 0)
            pages = 1 + random64() % 8;
        CHECK(vx_mem_create(pages, flags, 0, &memory) == VX_OK);
        CHECK(vx_signal_create(&signal) == VX_OK);
        CHECK(vx_doorbell_create(signal, 1, 2, &bell) == VX_OK);
        struct vx_msg m = {.tag = SESSION_ATTACH, .words = 7, .handles = 2};
        memcpy(m.word, talk_schema_hash, 32);
        m.word[4] = random64() % 4 ? half : awkward(half);
        m.word[5] = random64() % 8 ? memory.value : signal.value;
        m.word[6] = random64() % 8 ? bell.value : memory.value;
        if (random64() % 16 == 0) { // a short one, without the handles
            m.words = (uint32_t)(random64() % 7);
            m.handles = 0;
        }
        struct handle pending = {};
        CHECK(vx_call_start(w->endpoint, &m, 0, &pending) == VX_OK);
        pump(w);
        struct vx_msg reply = {};
        CHECK(vx_call_result(pending, &reply) == VX_OK);
        for (uint32_t h = 0; h < reply.handles; h++) {
            struct handle got = {reply.word[reply.words - reply.handles + h]};
            CHECK(vx_close(&got) == VX_OK);
        }
        CHECK(vx_close(&pending) == VX_OK && vx_close(&memory) == VX_OK);
        CHECK(vx_close(&signal) == VX_OK && vx_close(&bell) == VX_OK);
        pump(w);
        CHECK(vx_fake_handles() == before);
    }
}

// ---- a hostile server ----

struct liar {
    struct session_client client;
    struct handle endpoint;
};

static void lie(void *ctx, struct handle lent)
{
    (void)ctx;
    VX_INCOMING(in);
    if (vx_recv(lent, &in, 1, 0) != VX_OK || !in.token.value)
        return;
    struct vx_msg m = {};
    struct handle given = {};
    if ((uint32_t)in.msg.tag == SESSION_ATTACH) {
        // It keeps the client's memory, to scribble on.
        for (uint32_t i = 0; i < in.msg.handles; i++) {
            struct handle h = {in.msg.word[in.msg.words - in.msg.handles + i]};
            vx_close(&h);
        }
        CHECK(vx_endpoint_create(&given) == VX_OK);
        m = (struct vx_msg){
            .tag = SESSION_ATTACHED, .words = 1, .handles = 1, .word = {given.value}};
        static struct handle hold;
        CHECK(vx_duplicate(given, VX_R_ENDPOINT_REPLY, &hold) == VX_OK);
        vx_fake_serve(hold, lie, nullptr);
    } else {
        uint64_t half = SESSION_HALF_DEFAULT;
        m.tag = session_tag(1 + (uint32_t)(random64() % 5), awkward(256) % (1 << 20));
        m.words = (uint32_t)(random64() % (VX_MSG_WORDS + 1));
        for (uint32_t i = 0; i < m.words; i++)
            m.word[i] = random64() % 2 ? awkward(half) : random64();
        if (random64() % 8 == 0 && m.words) {
            CHECK(vx_signal_create(&given) == VX_OK);
            m.word[m.words - 1] = given.value;
            m.handles = 1;
        }
    }
    CHECK(vx_reply(&in.token, &m) == VX_OK);
    if (given.value)
        vx_close(&given);
}

static void test_client(void)
{
    static struct liar liar;
    static struct queue_event event;
    for (unsigned round = 0; round < 200; round++) {
        vx_fake_reset();
        struct handle self = {};
        CHECK(vx_endpoint_create(&self) == VX_OK);
        CHECK(vx_endpoint_create(&liar.endpoint) == VX_OK);
        vx_fake_serve(liar.endpoint, lie, nullptr);
        session_client_init(
            &liar.client, &(struct session_client_config){
                              .self = self, .service = liar.endpoint, .protocol = &talk_protocol});
        CHECK(session_client_attach(&liar.client, 0) == VX_OK);
        for (unsigned i = 0; i < 100; i++) {
            struct wire_message reply = reply_buffer();
            const struct talk_echo_reply *out;
            static const uint8_t bytes[512];
            int32_t result = talk_echo(
                &liar.client.wire, &(struct talk_echo_request){.bytes = {random64() % 512, bytes}},
                &reply, &out, 0);
            if (!result) {
                // Whatever it accepted is inside the message.
                CHECK(out->bytes.count <= WIRE_MAX);
                uint8_t sum = 0;
                for (size_t k = 0; k < out->bytes.count; k++)
                    sum ^= out->bytes.data[k];
                (void)sum;
            }
            wire_message_release(&reply);
            scribble(liar.client.base + 2 * liar.client.half, QUEUE_AREA, 1 + random64() % 12);
            if (random64() % 2) { // cursors that look possible
                uint64_t produced = liar.client.events.ring.mine + random64() % 80;
                memcpy(liar.client.base + 2 * liar.client.half, &produced, 8);
            }
            for (unsigned k = 0; k < 100 && session_client_next(&liar.client, &event); k++) {
                CHECK(event.size <= QUEUE_EVENT_MAX);
                if (event.kind != QUEUE_LOST)
                    session_client_event(&liar.client, &(struct talk_event_ops){}, nullptr, &event);
            }
            if (liar.client.events.ring.broken) {
                session_client_close(&liar.client);
                CHECK(session_client_attach(&liar.client, 0) == VX_OK);
            }
        }
        session_client_close(&liar.client);
    }
}

// The producer of a queue that its consumer scribbles on.
static void test_producer(void)
{
    static uint8_t area[QUEUE_AREA] __attribute__((aligned(8)));
    static struct queue_producer p;
    static uint8_t data[QUEUE_EVENT_MAX];
    for (unsigned round = 0; round < 2000; round++) {
        memset(area, 0, sizeof area);
        queue_create(area);
        CHECK(queue_producer_attach(&p, area, sizeof area));
        for (unsigned i = 0; i < 200; i++) {
            bool ring;
            if (random64() % 2)
                queue_post_edge(&p, data, random64() % (sizeof data + 8), 0, &ring);
            else
                queue_post_state(&p, (unsigned)(random64() % (QUEUE_STATES + 1)), data,
                                 random64() % (QUEUE_STATE_MAX + 8), 0, &ring);
            if (random64() % 4 == 0) { // cursors that move as they should not
                uint64_t cursor = p.ring.mine - random64() % 80;
                memcpy(area + 128, &cursor, 8);
            }
            if (random64() % 16 == 0)
                scribble(area, sizeof area, 1 + random64() % 4);
        }
    }
}

int main(void)
{
    test_server();
    test_attach();
    test_client();
    test_producer();
    return TEST_RESULT();
}
