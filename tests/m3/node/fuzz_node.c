// SPDX-License-Identifier: BSD-2-Clause
// The Node server's fuzz target (M3 exit criterion). Byte 0 picks the mode,
// byte 1 the allocation that fails, byte 2 the sessions' reply room and
// whether the carriage looks after held calls.
//
// Mode 0: the rest is read as a script of what clients and the service do:
// batches of every operation over a small set of fids and names, cancels,
// streams becoming ready, events taken, the tree changing and sessions ending.
// Mode 1: the rest is raw messages, each after its length, handed to the server
// as requests.
//
// Beyond memory safety (the sanitizers), it checks that every request is
// answered or held; that a reply decodes, has a result for each operation that
// ran and of its kind, and fits its room; that the failure names the first one
// that did not run; and that nothing is left when the tree is freed.
#include <stdlib.h>
#include <node/client.h>
#include <sysfake/fake.h>
#include "../../../lib/node/internal.h"

#if __STDC_HOSTED__
#include <string.h>
#endif

static void require(bool ok)
{
    if (!ok)
        abort();
}

enum { SESSIONS = 3, MESSAGES = 200, TOKENS = 0x7f000000 };

static struct {
    size_t live;
    size_t fail_in;
} heap;

static void *heap_alloc(void *ctx, size_t size)
{
    (void)ctx;
    if (heap.fail_in && !--heap.fail_in)
        return nullptr;
    heap.live++;
    return calloc(1, size);
}

static void heap_free(void *ctx, void *p)
{
    (void)ctx;
    heap.live--;
    free(p);
}

// What was asked under each token, to check the answer against.
static struct asked {
    uint32_t count;
    uint8_t tag[NODE_MAX_OPS];
    bool known, batch, answered;
    uint32_t reply_max;
} asked[MESSAGES + 1];

static unsigned messages, replies, ran[NODE_OP_CLUNK + 1];
static struct nodetree *tree;
static struct nodetree_session *session[SESSIONS];
static uint32_t reply_max;
static uint64_t mint_ticket;

static uint8_t server_tx[WIRE_MAX] __attribute__((aligned(8)));
static uint8_t copy[WIRE_MAX] __attribute__((aligned(8)));

static enum vx_status on_reply(struct wire_server *s, struct wire_return *to,
                               struct wire_message *reply)
{
    (void)s;
    unsigned n = (unsigned)(to->token.value - TOKENS);
    require(n <= messages && !asked[n].answered && reply->size <= WIRE_MAX);
    asked[n].answered = true;
    to->token.value = 0;
    replies++;
    struct wire_header header;
    memcpy(copy, reply->data, reply->size);
    struct wire_message m = {.data = copy,
                             .size = reply->size,
                             .capacity = sizeof copy,
                             .handles.count = reply->handles.count};
    require(!wire_decode_header(&m, &header) && header.kind == WIRE_REPLY);
    if (header.flags & WIRE_FLAG_ERROR || !asked[n].batch) {
        m.handles.count = 0;
        return VX_OK;
    }
    void *body;
    require(!wire_decode_body(&m, &node_batch_reply_type, &body));
    const struct node_batch_reply *r = body;
    require(!asked[n].reply_max || reply->size <= asked[n].reply_max || !r->results.count);
    require((r->handle.slot != 0) == (reply->handles.count == 1));
    require(r->results.count <= NODE_MAX_OPS);
    if (r->failure && r->failure->code == NODE_ERROR_TOO_MANY_OPS)
        require(!r->results.count);
    else if (r->failure)
        require(r->failure->index == r->results.count);
    if (asked[n].known) {
        require(r->failure || r->results.count == asked[n].count);
        for (uint32_t i = 0; i < r->results.count; i++)
            require(r->results.data[i].tag == asked[n].tag[i]);
    }
    for (uint32_t i = 0; i < r->results.count; i++)
        ran[r->results.data[i].tag]++;
    return VX_OK;
}

static const struct wire_server_ops server_ops = {on_reply};
static struct wire_server server = {.ops = &server_ops, .tx = server_tx, .tx_capacity = WIRE_MAX};

// ---- the service ----

static struct {
    uint8_t data[64];
    uint32_t count;
    bool closed;
    struct nodetree_source source;
} stream;

static enum node_error stream_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                   uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    if (!stream.count)
        return stream.closed ? NODE_OK : NODE_ERROR_WOULD_BLOCK;
    *count = max < stream.count ? max : stream.count;
    if (*count) {
        memcpy(buffer, stream.data, *count);
        memmove(stream.data, stream.data + *count, stream.count - *count);
        stream.count -= *count;
        nodetree_ready(tree, &stream.source);
    }
    return NODE_OK;
}

static enum node_error stream_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                    uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    uint32_t room = sizeof stream.data - stream.count;
    if (!room)
        return NODE_ERROR_WOULD_BLOCK;
    *count = size < room ? size : room;
    if (*count) {
        memcpy(stream.data + stream.count, data, *count);
        stream.count += *count;
        nodetree_ready(tree, &stream.source);
    }
    return NODE_OK;
}

static uint64_t stream_size(void *ctx)
{
    (void)ctx;
    return 100;
}

static enum node_error stream_open(void *ctx, void **open)
{
    (void)ctx;
    *open = heap_alloc(nullptr, 8);
    return *open ? NODE_OK : NODE_ERROR_NO_SPACE;
}

static void stream_close(void *ctx, void *open)
{
    (void)ctx;
    heap_free(nullptr, open);
}

static const struct nodetree_file_ops shared = {.read = stream_read, .write = stream_write};
static const struct nodetree_file_ops per_open = {
    .size = stream_size, .read = stream_read, .open = stream_open, .close = stream_close};

static void render(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "count %u\n", (unsigned)stream.count);
}

static enum node_error command(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    return n && text[0] == 'x' ? NODE_ERROR_UNSUPPORTED : NODE_OK;
}

static void refresh(void *ctx, struct treenode *dir)
{
    (void)ctx;
    struct treenode *n = nodetree_at(tree, "/proc/1");
    if (n)
        nodetree_remove(n);
    else
        nodetree_add_bytes(dir, "1", "p", 1, 0);
}

static enum vx_status connect(void *ctx, uint32_t rights, uint64_t ticket, struct handle *out)
{
    (void)ctx;
    (void)rights;
    if (ticket % 3 == 0) {
        mint_ticket = ticket;
        return VX_WOULD_BLOCK;
    }
    return vx_endpoint_create(out);
}

static enum vx_status mint(void *ctx, uint64_t from, const char *path, uint32_t rights,
                           uint64_t ticket, struct handle *out)
{
    (void)from;
    require(path[0] == '/' && strlen(path) < 40000);
    return connect(ctx, rights, ticket, out);
}

static enum vx_status share(void *ctx, struct handle memory, bool executable, struct handle *out)
{
    (void)ctx;
    (void)executable;
    return vx_duplicate(memory, VX_R_GRANT | VX_R_INSPECT, out);
}

static uint8_t memory_data[64];
static struct handle memory;

static void build(void)
{
    struct treenode *root = nodetree_root(tree);
    struct treenode *d = nodetree_add_dir(root, "d");
    nodetree_add_bytes(d, "a", "abcdef", 6, 0);
    nodetree_add_bytes(d, "b", "xyz", 3, 100);
    nodetree_add_dir(d, "d");
    nodetree_add_client_dir(root, "t", &(struct nodetree_limits){40, 4, 200});
    nodetree_add_text(root, "status", render, nullptr, nullptr);
    nodetree_add_text(root, "ctl", nullptr, command, nullptr);
    memset(&stream, 0, sizeof stream);
    struct treenode *s = nodetree_add_file(root, "s", &shared, nullptr);
    struct treenode *p = nodetree_add_file(root, "p", &per_open, nullptr);
    if (s)
        nodetree_set_source(s, &stream.source);
    if (p)
        nodetree_set_source(p, &stream.source);
    nodetree_add_memory(root, "m",
                        &(struct nodetree_memory){memory, memory_data, 8, 64, true, true, true});
    nodetree_add_service(root, "svc", connect, nullptr);
    nodetree_add_mount(root, "srv", connect, nullptr);
    nodetree_add_refresh_dir(root, "proc", refresh, nullptr);
}

// The carriage's part when it holds calls itself.
static struct held {
    struct wire_responder responder;
    struct nodetree_batch *batch; // null: a free entry
    void *record;
} held[MESSAGES];
static bool holds;

static void hold(void *ctx, void *record, struct wire_responder *r, struct nodetree_batch *batch)
{
    (void)ctx;
    struct held *h = held;
    while (h->batch)
        h++;
    require(h < held + MESSAGES);
    *h = (struct held){wire_responder_keep(r), batch, record};
}

static struct wire_responder unhold(void *ctx, void *record)
{
    (void)ctx;
    struct held *h = held;
    while (!h->batch || h->record != record)
        h++;
    require(h < held + MESSAGES);
    h->batch = nullptr;
    return wire_responder_keep(&h->responder);
}

static const struct nodetree_holder holder = {8, hold, unhold};

static void new_session(unsigned i)
{
    static const uint32_t rights[SESSIONS] = {0x3f, 0x3f, NODE_RIGHTS_READ};
    session[i] = nodetree_session_new(
        tree, nodetree_root(tree),
        &(struct nodetree_session_config){
            .rights = rights[i], .reply_max = reply_max, .holder = holds ? &holder : nullptr});
}

// ---- reading the script ----

static const uint8_t *script;
static size_t left;

static uint8_t byte(void)
{
    if (!left)
        return 0;
    left--;
    return *script++;
}

static uint32_t fid(void)
{
    return byte() % 8;
}

static const char *name(void)
{
    static const char *const names[] = {"d", "a",  "b",   "t",   "status", "ctl", "s",
                                        "p", "m",  "svc", "srv", "proc",   "1",   "x",
                                        "y", "..", "",    ".",   "a/b",    "z"};
    return names[byte() % (sizeof names / sizeof *names)];
}

static const char *path(void)
{
    static const char *const paths[] = {
        "",     "d",      "d/a",   "d/b",     "d/d",
        "t",    "status", "ctl",   "s",       "p",
        "m",    "svc",    "srv",   "proc",    "proc/1",
        "t/x",  "t/y",    "t/x/x", "t/x/y",   "no",
        "d/..", "d/a/a",  "srv/q", "t/x/x/x", "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a"};
    return paths[byte() % (sizeof paths / sizeof *paths)];
}

static uint64_t number(void)
{
    static const uint64_t some[] = {0,
                                    1,
                                    2,
                                    3,
                                    5,
                                    6,
                                    7,
                                    8,
                                    16,
                                    63,
                                    64,
                                    65,
                                    100,
                                    200,
                                    201,
                                    255,
                                    256,
                                    1000,
                                    32768,
                                    32769,
                                    65536,
                                    UINT32_MAX,
                                    UINT64_MAX - 1,
                                    UINT64_MAX};
    return some[byte() % (sizeof some / sizeof *some)];
}

static uint8_t bytes[NODE_MAX_IO + 8];

static void add_op(struct node_builder *b)
{
    static const struct node_value_integer integer = {3};
    static const struct node_value_data data = {{40, bytes}};
    static const struct node_value values[] = {
        {.tag = NODE_VALUE_INTEGER, .integer = &integer},
        {.tag = NODE_VALUE_DATA, .data = &data},
    };
    static int64_t mtime;
    static uint64_t size;
    switch (byte() % 16) {
    case 0: {
        uint32_t from = fid(), to = fid();
        node_build_walk(b, from, to, path());
        break;
    }
    case 1:
        node_build_stat(b, fid(), byte() % 16);
        break;
    case 2: {
        uint32_t f = fid();
        uint64_t cursor = number();
        uint32_t max = (uint32_t)number();
        node_build_readdir(b, f, cursor, max, byte() % 16);
        break;
    }
    case 3: {
        uint32_t f = fid();
        uint64_t offset = number();
        uint32_t max = (uint32_t)number();
        node_build_read(b, f, offset, max, byte() % 4);
        break;
    }
    case 4: {
        uint32_t f = fid();
        uint64_t offset = number();
        size_t n = number() % (sizeof bytes);
        bytes[0] = byte();
        node_build_write(b, f, offset, bytes, n, byte() % 4);
        break;
    }
    case 5: {
        uint32_t dir = fid(), to = fid();
        const char *n = name();
        uint8_t how = byte();
        node_build_create(b, dir, to, n, 1 + how % 3, how & 4);
        break;
    }
    case 6:
        node_build_remove(b, fid());
        break;
    case 7: {
        uint32_t f = fid(), dir = fid();
        const char *n = name();
        node_build_rename(b, f, dir, n, byte() & 1);
        break;
    }
    case 8: {
        uint32_t f = fid();
        uint8_t which = byte();
        mtime = (int64_t)number();
        size = number();
        node_build_setstat(b, f, which & 1 ? name() : nullptr, which & 2 ? &mtime : nullptr,
                           which & 4 ? &size : nullptr);
        break;
    }
    case 9: {
        uint32_t f = fid();
        const char *n = name();
        node_build_setattr(b, f, n, &values[byte() % 2]);
        break;
    }
    case 10: {
        uint32_t f = fid();
        node_build_delattr(b, f, name());
        break;
    }
    case 11:
        node_build_sync(b, fid());
        break;
    case 12: {
        uint32_t f = fid();
        node_build_watch(b, f, number() % 80);
        break;
    }
    case 13:
        node_build_export(b, fid());
        break;
    case 14: {
        uint32_t f = fid();
        node_build_attenuate(b, f, byte() % 64);
        break;
    }
    default:
        node_build_clunk(b, fid());
        break;
    }
}

// Hands a message to a session's server as one request.
static void deliver(unsigned s, struct wire_message *m, const struct asked *what)
{
    if (messages == MESSAGES || !session[s])
        return;
    unsigned n = ++messages;
    asked[n] = *what;
    asked[n].reply_max = session[s]->config.reply_max;
    struct wire_return to = {.token = {TOKENS + n}};
    enum vx_status status = node_dispatch(&nodetree_ops, session[s], &server, &to, m);
    if (status != VX_OK)
        asked[n].answered = true; // the carriage's to refuse
    require(!to.token.value || status != VX_OK);
}

static uint8_t request[WIRE_MAX] __attribute__((aligned(8)));

static void send_batch(unsigned s, const struct node_builder *b)
{
    struct node_batch_request body = {{b->count, b->op}};
    struct wire_message m = {.data = request, .capacity = sizeof request};
    struct asked what = {.count = b->count, .known = true, .batch = true};
    for (uint32_t i = 0; i < b->count; i++)
        what.tag[i] = (uint8_t)b->op[i].tag;
    if (b->full ||
        wire_encode(&m,
                    &(struct wire_header){
                        .txid = 1, .kind = WIRE_REQUEST, .ordinal = node_methods[0].ordinal},
                    node_methods[0].request, &body, nullptr))
        return;
    deliver(s, &m, &what);
}

static void take_events(struct nodetree_session *s)
{
    static uint8_t data[1024] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    while (s && nodetree_session_event(s, &m)) {
        void *body;
        require(!wire_decode_body(&m, &node_changed_event_type, &body));
    }
}

static void memory_call(unsigned s)
{
    struct node_memory_request body = {fid(), byte() & 1};
    struct wire_message m = {.data = request, .capacity = sizeof request};
    require(!wire_encode(
        &m,
        &(struct wire_header){.txid = 1, .kind = WIRE_REQUEST, .ordinal = node_methods[2].ordinal},
        node_methods[2].request, &body, nullptr));
    deliver(s, &m, &(struct asked){});
}

static void act(void)
{
    static struct node_builder b;
    uint8_t what = byte();
    unsigned s = byte() % SESSIONS;
    switch (what % 16) {
    default: { // most of it is batches
        node_build(&b);
        for (unsigned n = 1 + byte() % 8; n; n--)
            add_op(&b);
        send_batch(s, &b);
        break;
    }
    case 9: { // a caller cancels
        if (!messages)
            break;
        vx_handle token = TOKENS + 1 + byte() % messages;
        if (!holds) {
            nodetree_call_gone(tree, token);
            break;
        }
        for (struct held *h = held; h < held + MESSAGES; h++) {
            if (h->batch && h->responder.to.token.value == token) {
                struct nodetree_batch *batch = h->batch;
                h->batch = nullptr;
                wire_responder_drop(&h->responder);
                nodetree_held_gone(batch);
                break;
            }
        }
        break;
    }
    case 10:
        if (byte() & 1) {
            uint32_t count;
            stream_write(nullptr, nullptr, 0, bytes, byte() % 16, &count);
        } else {
            stream.closed = byte() & 1;
            nodetree_ready(tree, &stream.source);
        }
        break;
    case 11:
        take_events(session[s]);
        break;
    case 12: { // the service changes its tree
        const char *p = path();
        struct treenode *n = nodetree_at(tree, p);
        if (!n || (n != nodetree_root(tree) && byte() % 4 == 0)) {
            if (n)
                nodetree_remove(n);
            else
                nodetree_add_bytes(nodetree_root(tree), name(), "n", 1, 10);
        } else {
            nodetree_changed(n);
        }
        break;
    }
    case 13:
        if (byte() % 4 == 0) {
            if (session[s])
                nodetree_session_end(session[s]);
            new_session(s);
        }
        break;
    case 14: {
        struct handle h = {};
        if (byte() & 1)
            require(vx_endpoint_create(&h) == VX_OK);
        nodetree_mint_done(tree, mint_ticket, h.value ? VX_OK : VX_NO_MEMORY, h);
        break;
    }
    case 15:
        memory_call(s);
        break;
    }
}

// A few fids, so that requests of either mode have something to name.
static void prologue(void)
{
    static struct node_builder b;
    node_build(&b);
    node_build_walk(&b, 0, 1, "d");
    node_build_walk(&b, 0, 3, "t");
    node_build_create(&b, 3, 2, "y", NODE_KIND_FILE, false); // a client's own
    node_build_create(&b, 3, 5, "x", NODE_KIND_DIRECTORY, false);
    node_build_walk(&b, 0, 4, "s");
    node_build_walk(&b, 0, 6, "p");
    node_build_walk(&b, 0, 7, "m");
    for (unsigned s = 0; s < SESSIONS; s++)
        send_batch(s, &b);
}

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size)
{
    if (size < 3)
        return 0;
    vx_fake_reset();
    script = input + 3;
    left = size - 3;
    messages = replies = 0;
    mint_ticket = 0;
    memset(asked, 0, sizeof asked);
    reply_max = input[2] % 4 == 1 ? 128 : input[2] % 4 == 2 ? 4096 : 0;
    heap.live = 0;
    holds = input[2] & 8;
    memset(held, 0, sizeof held);
    require(vx_endpoint_create(&memory) == VX_OK);
    heap.fail_in = 0;
    tree = nodetree_new(&(struct nodetree_config){
        .heap = {heap_alloc, heap_free, nullptr},
        .minter = {mint, nullptr},
        .share_memory = share,
    });
    require(tree);
    build();
    for (unsigned i = 0; i < SESSIONS; i++)
        new_session(i);
    prologue();
    heap.fail_in = input[1];
    if (input[0] % 2 == 0) {
        while (left && messages < MESSAGES)
            act();
    } else {
        while (left >= 2 && messages < MESSAGES) {
            size_t n = byte();
            n |= (size_t)byte() << 8;
            if (n > left)
                n = left;
            // Exactly its size, so that one byte too far is seen.
            uint8_t *data = malloc(n ? n : 1);
            if (n)
                memcpy(data, script, n);
            script += n;
            left -= n;
            struct wire_message m = {.data = data, .size = n, .capacity = n};
            struct wire_header header;
            struct asked what = {};
            if (!wire_decode_header(&m, &header))
                what.batch = header.ordinal == node_methods[0].ordinal;
            deliver(n % SESSIONS, &m, &what);
            free(data);
        }
    }
    // Every request is answered or held, and what is held is counted.
    unsigned open = 0, by_session = 0;
    for (unsigned n = 1; n <= messages; n++)
        open += !asked[n].answered;
    for (struct nodetree_session *s = tree->sessions; s; s = s->next) {
        require(s->held <= NODETREE_MAX_HELD);
        by_session += s->held;
    }
    require(by_session <= open); // the rest were canceled
    for (unsigned i = 0; i < SESSIONS; i++)
        take_events(session[i]);
    heap.fail_in = 0;
    nodetree_free(tree);
    for (unsigned i = 0; i < MESSAGES; i++)
        require(!held[i].batch); // each was taken back
    require(heap.live == 0);
    return 0;
}
