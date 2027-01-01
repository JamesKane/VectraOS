// SPDX-License-Identifier: BSD-2-Clause
#include <node/bulk.h>
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <sysfake/fake.h>
#include <urt/runtime.h>

// The server's heap, counted so that a ring not freed shows.
static size_t live;

void *vx_alloc(size_t size)
{
    live++;
    return calloc(1, size ? size : 1);
}

void vx_free(void *p)
{
    if (p)
        live--;
    free(p);
}

enum { BELL_RING = 1, BELL_GONE = 2, FILE_SIZE = 1 << 20 };

static struct {
    struct handle self, endpoint;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    struct session_client client;
    struct nodetree_source source;
    struct treenode *pipe;
    char pipe_bytes[64];
    uint32_t pipe_size;
    uint64_t time;
} w;

static uint64_t clock_now(void *ctx)
{
    (void)ctx;
    return ++w.time;
}

static void serve_calls(void *ctx, struct handle endpoint)
{
    (void)ctx;
    (void)endpoint;
    while (session_server_receive(&w.serve.carriage, 1) == VX_OK) {
    }
}

// Everything the server has to do: notices, the rings' Signals and timers.
static void step(void)
{
    for (int i = 0; i < 16; i++)
        dispatch_step(&w.loop, 1);
}

static enum node_error pipe_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    if (!w.pipe_size)
        return NODE_ERROR_WOULD_BLOCK;
    *count = w.pipe_size < max ? w.pipe_size : max;
    memcpy(buffer, w.pipe_bytes, *count);
    w.pipe_size = 0;
    return NODE_OK;
}

static const struct nodetree_file_ops pipe_ops = {.read = pipe_read};

static enum node_error push(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    if (n > sizeof w.pipe_bytes)
        return NODE_ERROR_INVALID;
    memcpy(w.pipe_bytes, text, n);
    w.pipe_size = (uint32_t)n;
    nodetree_ready_node(w.pipe);
    return NODE_OK;
}

// ---- calls ----

enum { ROOT, DATA, PIPE, DIR, CTL, SPARE };

static int32_t call(struct node_builder *b)
{
    static uint8_t bytes[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = bytes, .capacity = sizeof bytes};
    const struct node_batch_reply *out;
    int32_t result = node_build_call(b, &w.client.wire, &reply, &out, 0);
    if (!result)
        result = node_reply_error(out);
    wire_message_release(&reply);
    return result;
}

static int32_t walk(uint32_t to, const char *path)
{
    static struct node_builder b;
    node_build(&b);
    node_build_walk(&b, ROOT, to, path);
    return call(&b);
}

static void command(const char *text)
{
    static struct node_builder b;
    node_build(&b);
    node_build_write(&b, CTL, 0, text, strlen(text), 0);
    CHECK(call(&b) == 0);
}

static int32_t clunk(uint32_t fid)
{
    static struct node_builder b;
    node_build(&b);
    node_build_clunk(&b, fid);
    return call(&b);
}

// ---- a client's end of a ring, by hand ----

struct raw {
    struct handle memory, up, down;
    uint8_t *base, *data;
    struct node_bulk_layout layout;
    struct ring sq, cq;
};

// What to get wrong.
enum wrong { RIGHT, SMALL_MEMORY, LAZY_MEMORY, NOT_A_SIGNAL, NOT_A_DOORBELL, BAD_RING };

static int32_t attach_as(struct raw *r, uint32_t fid, uint32_t entries, uint64_t data_size,
                         enum wrong wrong)
{
    *r = (struct raw){};
    if (!node_bulk_layout(NODE_BULK_ENTRIES, NODE_BULK_IO, &r->layout))
        return -1;
    struct node_bulk_layout asked;
    if (node_bulk_layout(entries, data_size, &asked))
        r->layout = asked;
    uint64_t pages = (r->layout.size + 4095) / 4096;
    CHECK(vx_mem_create(wrong == SMALL_MEMORY ? pages - 1 : pages,
                        wrong == LAZY_MEMORY ? 0 : VX_MEM_EAGER, 0, &r->memory) == VX_OK);
    uint64_t at = 0;
    CHECK(vx_map(w.self, r->memory, 0, (wrong == SMALL_MEMORY ? pages - 1 : pages) * 4096, 0,
                 VX_MAP_READ | VX_MAP_WRITE, &at) == VX_OK);
    r->base = (uint8_t *)(uintptr_t)at;
    r->data = r->base + r->layout.data_at;
    struct ring_shape sq = r->layout.sq;
    if (wrong == BAD_RING)
        sq.format++;
    ring_create(r->base, &sq);
    ring_create(r->base + r->layout.cq_at, &r->layout.cq);
    CHECK(ring_attach(&r->sq, r->base, ring_bytes(&sq), &sq, RING_PRODUCER));
    CHECK(ring_attach(&r->cq, r->base + r->layout.cq_at, ring_bytes(&r->layout.cq), &r->layout.cq,
                      RING_CONSUMER));
    CHECK(vx_signal_create(&r->up) == VX_OK && vx_signal_create(&r->down) == VX_OK);
    struct handle memory = {}, signal = {}, bell = {};
    CHECK(vx_duplicate(r->memory,
                       VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE,
                       &memory) == VX_OK);
    CHECK(vx_duplicate(r->up, VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_WAIT, &signal) == VX_OK);
    CHECK(vx_doorbell_create(r->down, BELL_RING, BELL_GONE, &bell) == VX_OK);
    if (wrong == NOT_A_SIGNAL) {
        vx_close(&signal);
        CHECK(vx_endpoint_create(&signal) == VX_OK);
    }
    if (wrong == NOT_A_DOORBELL) {
        vx_close(&bell);
        CHECK(vx_signal_create(&bell) == VX_OK);
    }
    struct wire_handles handles = {};
    const struct node_attach_ring_request request = {.fid = fid,
                                                     .memory = wire_put(&handles, memory),
                                                     .signal = wire_put(&handles, signal),
                                                     .doorbell = wire_put(&handles, bell),
                                                     .entries = entries,
                                                     .data_size = data_size};
    static uint8_t bytes[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = bytes, .capacity = sizeof bytes};
    int32_t result = node_attach_ring(&w.client.wire, &request, &handles, &reply, 0);
    wire_handles_close(&handles);
    wire_message_release(&reply);
    return result;
}

static int32_t attach(struct raw *r, uint32_t fid)
{
    return attach_as(r, fid, NODE_BULK_ENTRIES, 1 << 20, RIGHT);
}

static void drop(struct raw *r)
{
    CHECK(vx_unmap(w.self, (uintptr_t)r->base, (r->layout.size + 4095) / 4096 * 4096) == VX_OK);
    vx_close(&r->memory);
    vx_close(&r->up);
    vx_close(&r->down);
}

static void submit(struct raw *r, uint32_t op, uint64_t tag, uint64_t offset, uint64_t data,
                   uint64_t length)
{
    struct node_sqe *slot = ring_produce(&r->sq);
    CHECK(slot != nullptr);
    if (!slot)
        return;
    *slot = (struct node_sqe){
        .head = {.op = op, .tag = tag}, .offset = offset, .length = length, .data = data};
    bool peer = false;
    ring_publish(&r->sq, &peer);
    CHECK(vx_signal_raise(r->up, 1) == VX_OK);
}

static bool completion(struct raw *r, struct queue_cqe *out)
{
    const struct queue_cqe *slot = ring_consume(&r->cq);
    if (!slot)
        return false;
    memcpy(out, slot, sizeof *out);
    bool peer = false;
    ring_release(&r->cq, &peer);
    if (peer)
        CHECK(vx_signal_raise(r->up, 1) == VX_OK);
    return true;
}

static bool completes(struct raw *r, uint64_t tag, int32_t status, uint32_t count)
{
    struct queue_cqe c = {};
    step();
    return completion(r, &c) && c.tag == tag && c.status == status && c.count == count;
}

static bool is_gone(struct raw *r)
{
    uint64_t bits = 0;
    return vx_signal_wait(r->down, BELL_GONE, 1, 0, &bits) == VX_OK && bits;
}

// ---- the world ----

static void start(void)
{
    vx_fake_reset();
    CHECK(vx_endpoint_create(&w.self) == VX_OK);
    CHECK(vx_endpoint_create(&w.endpoint) == VX_OK);
    vx_fake_serve(w.endpoint, serve_calls, nullptr);
    w.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    struct treenode *root = nodetree_root(w.tree);
    CHECK(nodetree_add_bytes(root, "data", nullptr, 0, FILE_SIZE));
    w.pipe = nodetree_add_file(root, "pipe", &pipe_ops, nullptr);
    CHECK(nodetree_add_dir(root, "dir"));
    CHECK(nodetree_add_text(root, "ctl", nullptr, push, nullptr));
    CHECK(dispatch_init(&w.loop, &(struct dispatch_config){.now = clock_now}) == VX_OK);
    CHECK(nodeserve_start(&w.serve, &(struct nodeserve_config){.self = w.self,
                                                               .endpoint = w.endpoint,
                                                               .tree = w.tree,
                                                               .dispatcher = &w.loop}) == VX_OK);
    session_client_init(&w.client, &(struct session_client_config){.self = w.self,
                                                                   .service = w.endpoint,
                                                                   .protocol = &node_protocol});
    CHECK(session_client_attach(&w.client, 0) == VX_OK);
    CHECK(walk(DATA, "data") == 0 && walk(PIPE, "pipe") == 0 && walk(DIR, "dir") == 0 &&
          walk(CTL, "ctl") == 0);
}

static void test_bytes(void)
{
    struct raw r;
    CHECK(attach(&r, DATA) == 0);
    // More than a message's worth, both ways.
    for (uint32_t i = 0; i < NODE_BULK_IO; i++)
        r.data[i] = (uint8_t)(i * 7);
    submit(&r, NODE_BULK_WRITE, 1, 0, 0, NODE_BULK_IO);
    CHECK(completes(&r, 1, 0, NODE_BULK_IO));
    submit(&r, NODE_BULK_READ, 2, 0, NODE_BULK_IO, NODE_BULK_IO);
    CHECK(completes(&r, 2, 0, NODE_BULK_IO));
    CHECK(!memcmp(r.data, r.data + NODE_BULK_IO, NODE_BULK_IO));
    // Past the end, and an entry longer than one moves.
    submit(&r, NODE_BULK_READ, 3, NODE_BULK_IO, 0, 4096);
    CHECK(completes(&r, 3, 0, 0));
    submit(&r, NODE_BULK_WRITE, 4, 0, 0, 1 << 20);
    CHECK(completes(&r, 4, 0, NODE_BULK_IO));
    CHECK(clunk(DATA) == 0);
    step();
    CHECK(is_gone(&r));
    drop(&r);
    CHECK(walk(DATA, "data") == 0);
}

static void test_held_entries(void)
{
    struct raw r;
    CHECK(attach(&r, PIPE) == 0);
    submit(&r, NODE_BULK_READ, 1, 0, 0, 64);
    submit(&r, NODE_BULK_READ, 2, 0, 64, 64);
    step();
    struct queue_cqe c;
    CHECK(!completion(&r, &c));
    command("hello");
    CHECK(completes(&r, 1, 0, 5) && !memcmp(r.data, "hello", 5));
    CHECK(!completion(&r, &c));
    command("again");
    CHECK(completes(&r, 2, 0, 5) && !memcmp(r.data + 64, "again", 5));
    // Clunked with one held: the ring is over and nothing is told of it.
    submit(&r, NODE_BULK_READ, 3, 0, 0, 64);
    step();
    CHECK(clunk(PIPE) == 0);
    step();
    command("late");
    step();
    CHECK(!completion(&r, &c) && is_gone(&r));
    drop(&r);
    CHECK(walk(PIPE, "pipe") == 0);
}

static void test_hostile_attach(void)
{
    unsigned handles = vx_fake_handles();
    size_t before = live;
    struct raw r;
    const struct {
        uint32_t fid, entries;
        uint64_t data_size;
        enum wrong wrong;
        int32_t result;
    } bad[] = {
        {DATA, 0, 4096, RIGHT, NODE_ERROR_INVALID},
        {DATA, 3, 4096, RIGHT, NODE_ERROR_INVALID},
        {DATA, 128, 4096, RIGHT, NODE_ERROR_INVALID},
        {DATA, 16, 0, RIGHT, NODE_ERROR_INVALID},
        {DATA, 16, NODE_BULK_DATA_MAX + 1, RIGHT, NODE_ERROR_INVALID},
        {DATA, 16, UINT64_MAX, RIGHT, NODE_ERROR_INVALID},
        {DATA, 16, 8192, SMALL_MEMORY, NODE_ERROR_INVALID},
        {DATA, 16, 8192, LAZY_MEMORY, NODE_ERROR_INVALID},
        {DATA, 16, 8192, NOT_A_SIGNAL, NODE_ERROR_INVALID},
        {DATA, 16, 8192, NOT_A_DOORBELL, NODE_ERROR_INVALID},
        {DATA, 16, 8192, BAD_RING, NODE_ERROR_INVALID},
        {SPARE, 16, 8192, RIGHT, NODE_ERROR_INVALID},
        {DIR, 16, 8192, RIGHT, NODE_ERROR_IS_DIRECTORY},
    };
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        CHECK(attach_as(&r, bad[i].fid, bad[i].entries, bad[i].data_size, bad[i].wrong) ==
              bad[i].result);
        step();
        drop(&r);
    }
    // One ring a fid.
    struct raw ring[NODESERVE_RINGS_PER_SESSION], extra;
    CHECK(attach(&ring[0], DATA) == 0);
    CHECK(attach(&extra, DATA) == NODE_ERROR_INVALID);
    drop(&extra);
    // And only so many a session.
    for (uint32_t i = 1; i < NODESERVE_RINGS_PER_SESSION; i++) {
        CHECK(walk(SPARE + i, "data") == 0);
        CHECK(attach(&ring[i], SPARE + i) == 0);
    }
    CHECK(walk(SPARE, "data") == 0);
    CHECK(attach(&extra, SPARE) == NODE_ERROR_NO_SPACE);
    drop(&extra);
    for (uint32_t i = 0; i < NODESERVE_RINGS_PER_SESSION; i++) {
        CHECK(clunk(i ? SPARE + i : DATA) == 0);
        step();
        drop(&ring[i]);
    }
    CHECK(clunk(SPARE) == 0 && walk(DATA, "data") == 0);
    step();
    CHECK(vx_fake_handles() == handles);
    CHECK(live == before); // the scratch buffer was made by an earlier test
}

static void test_hostile_entries(void)
{
    struct raw r;
    CHECK(attach(&r, DATA) == 0);
    uint64_t size = 1 << 20;
    submit(&r, 9, 1, 0, 0, 8);
    CHECK(completes(&r, 1, NODE_ERROR_INVALID, 0));
    submit(&r, NODE_BULK_READ, 2, 0, size + 1, 0);
    CHECK(completes(&r, 2, NODE_ERROR_INVALID, 0));
    submit(&r, NODE_BULK_READ, 3, 0, size - 8, 16);
    CHECK(completes(&r, 3, NODE_ERROR_INVALID, 0));
    submit(&r, NODE_BULK_WRITE, 4, 0, 16, UINT64_MAX - 8);
    CHECK(completes(&r, 4, NODE_ERROR_INVALID, 0));
    submit(&r, NODE_BULK_WRITE, 5, UINT64_MAX, 0, 16);
    CHECK(completes(&r, 5, NODE_ERROR_NO_SPACE, 0));
    CHECK(clunk(DATA) == 0);
    step();
    drop(&r);

    // The fid's rights hold for every entry.
    static struct node_builder b;
    CHECK(walk(DATA, "data") == 0);
    node_build(&b);
    node_build_attenuate(&b, DATA, NODE_RIGHTS_READ);
    CHECK(call(&b) == 0);
    CHECK(attach(&r, DATA) == 0);
    submit(&r, NODE_BULK_WRITE, 6, 0, 0, 8);
    CHECK(completes(&r, 6, NODE_ERROR_DENIED, 0));
    CHECK(clunk(DATA) == 0 && walk(DATA, "data") == 0);
    step();
    drop(&r);
}

// A client that takes no completions gets no more run than the ring holds.
static void test_deaf_client(void)
{
    struct raw r;
    CHECK(attach_as(&r, DATA, 4, 4096, RIGHT) == 0);
    // Four fill the completion ring, four more wait in the server for room, and
    // the third four stay in the submission ring.
    for (uint32_t batch = 0; batch < 3; batch++) {
        for (uint32_t i = 0; i < 4; i++)
            submit(&r, NODE_BULK_READ, batch * 4 + i, 0, 0, 8);
        step();
    }
    CHECK(ring_produce(&r.sq) == nullptr);
    struct queue_cqe c;
    uint32_t seen = 0;
    for (int round = 0; round < 4; round++) {
        step();
        while (completion(&r, &c)) {
            CHECK(c.tag == seen && !c.status);
            seen++;
        }
    }
    CHECK(seen == 12);
    CHECK(clunk(DATA) == 0 && walk(DATA, "data") == 0);
    step();
    drop(&r);
}

static void test_scribbled(void)
{
    unsigned handles = vx_fake_handles();
    struct raw r;
    CHECK(attach(&r, DATA) == 0);
    // A producer cursor from nowhere: the ring is broken and the server lets it
    // go, keeping the session.
    *(uint64_t *)r.base = UINT64_C(1) << 40;
    CHECK(vx_signal_raise(r.up, 1) == VX_OK);
    step();
    CHECK(is_gone(&r));
    drop(&r);
    CHECK(vx_fake_handles() == handles);
    command("still here");
    CHECK(attach(&r, DATA) == 0);
    submit(&r, NODE_BULK_WRITE, 1, 0, 0, 8);
    CHECK(completes(&r, 1, 0, 8));
    CHECK(clunk(DATA) == 0 && walk(DATA, "data") == 0);
    step();
    drop(&r);
}

// An entry's write lets a call that waited go on, and the call clunks the ring's
// fid: the ring ends while the server is taking its entries.
static void test_ended_by_a_retry(void)
{
    struct raw r;
    CHECK(attach(&r, CTL) == 0);
    static struct node_builder b;
    static uint8_t bytes[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = bytes, .capacity = sizeof bytes};
    struct wire_call pending;
    // Nothing left in the pipe: the read below has to wait.
    node_build(&b);
    node_build_read(&b, PIPE, 0, 64, 0);
    (void)call(&b);
    node_build(&b);
    node_build_read(&b, PIPE, 0, 64, NODE_IO_FLAGS_WAIT);
    node_build_clunk(&b, CTL);
    CHECK(node_build_start(&b, &w.client.wire, 0, &pending) == 0);
    serve_calls(nullptr, w.endpoint);
    const struct node_batch_reply *out;
    CHECK(node_batch_finish(&w.client.wire, &pending, &reply, &out) == -(int32_t)VX_WOULD_BLOCK);
    memcpy(r.data, "go", 2);
    submit(&r, NODE_BULK_WRITE, 1, 0, 0, 2);
    submit(&r, NODE_BULK_WRITE, 2, 0, 0, 2);
    step();
    CHECK(node_batch_finish(&w.client.wire, &pending, &reply, &out) == 0 && !out->failure);
    wire_message_release(&reply);
    CHECK(is_gone(&r));
    for (uint32_t i = 0; i < NODESERVE_RINGS; i++)
        CHECK(!w.serve.ring[i]);
    drop(&r);
    CHECK(walk(CTL, "ctl") == 0);
}

// A session of the tree's, as one attached through that cookie's badge.
static struct nodetree_session *session_of(uint64_t grant)
{
    return nodetree_session_new(
        w.tree, nodetree_root(w.tree),
        &(struct nodetree_session_config){.rights = NODE_RIGHTS_READ, .grant = grant});
}

// A grant's words, as a per-client server reads them (system §7.3).
static void test_words(void)
{
    static const char line[] = "grant 9 r /dir 'proto=noise-ik' 'a b' '' 'it''s' '#x'";
    CHECK(nodeserve_command(&w.serve, line, strlen(line)) == NODE_OK);
    struct nodetree_session *s = session_of(9), *holder = session_of(0), *other = session_of(8);
    size_t at = 0;
    static const char *const want[] = {"proto=noise-ik", "a b", "", "it's", "#x"};
    for (size_t i = 0; i < sizeof want / sizeof *want; i++) {
        const char *word = nodeserve_word(&w.serve, s, &at);
        CHECK(word && !strcmp(word, want[i]));
    }
    CHECK(!nodeserve_word(&w.serve, s, &at));
    CHECK(nodeserve_has_word(&w.serve, s, "a b") && !nodeserve_has_word(&w.serve, s, "a"));
    at = 0;
    CHECK(!nodeserve_word(&w.serve, holder, &at) && !nodeserve_word(&w.serve, other, &at) &&
          !nodeserve_word(&w.serve, nullptr, &at));
    // Granted again with no words: none are left.
    CHECK(nodeserve_command(&w.serve, "grant 9 r /dir", 14) == NODE_OK);
    CHECK(!nodeserve_word(&w.serve, s, &at));
    CHECK(nodeserve_command(&w.serve, line, strlen(line)) == NODE_OK);
    CHECK(nodeserve_command(&w.serve, "revoke 9", 8) == NODE_OK);
    CHECK(!nodeserve_word(&w.serve, s, &at));
    nodetree_session_end(s);
    nodetree_session_end(holder);
    nodetree_session_end(other);
}

// The launcher's lines: a verb and no more than it takes.
static void test_commands(void)
{
    const struct {
        const char *line;
        enum node_error result;
    } lines[] = {
        {"grant 7 r /dir", NODE_OK},
        {"revoke 7 /dir", NODE_ERROR_INVALID},
        {"revoke 7", NODE_OK},
        {"restart 7", NODE_ERROR_UNSUPPORTED},
        {"grant 7 r /dir 'open", NODE_ERROR_INVALID},
        {"grant 7 r /dir a\nb", NODE_ERROR_INVALID},
    };
    for (size_t i = 0; i < sizeof lines / sizeof *lines; i++)
        CHECK(nodeserve_command(&w.serve, lines[i].line, strlen(lines[i].line)) == lines[i].result);
    test_words();
}

// The session goes with entries held: the rings with it, and nothing leaks.
static void test_client_gone(void)
{
    struct raw r;
    CHECK(attach(&r, PIPE) == 0);
    submit(&r, NODE_BULK_READ, 1, 0, 0, 64);
    step();
    session_client_close(&w.client);
    serve_calls(nullptr, w.endpoint);
    step();
    CHECK(is_gone(&r));
    for (uint32_t i = 0; i < NODESERVE_RINGS; i++)
        CHECK(!w.serve.ring[i]);
    drop(&r);
}

int main(void)
{
    start();
    test_bytes();
    test_held_entries();
    test_hostile_attach();
    test_hostile_entries();
    test_deaf_client();
    test_scribbled();
    test_commands();
    test_ended_by_a_retry();
    test_client_gone();
    nodeserve_close(&w.serve);
    nodetree_free(w.tree);
    CHECK(live == 0);
    return TEST_RESULT();
}
