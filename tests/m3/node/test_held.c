// SPDX-License-Identifier: BSD-2-Clause
// Held calls and cancel (system §3.3, §4.4), watch (§4.6), capabilities and
// memory (§4.1, §4.2), and running out of memory at every point.
#include "rig.h"

// ---- streams ----

struct pipe {
    char data[8];
    uint32_t count;
    bool closed;
    struct nodetree_source source; // both files
};

static struct pipe pipe;

static enum node_error pipe_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    if (!pipe.count)
        return pipe.closed ? NODE_OK : NODE_ERROR_WOULD_BLOCK;
    *count = max < pipe.count ? max : pipe.count;
    memcpy(buffer, pipe.data, *count);
    memmove(pipe.data, pipe.data + *count, pipe.count - *count);
    pipe.count -= *count;
    nodetree_ready(rig.tree, &pipe.source); // there is room
    return NODE_OK;
}

static enum node_error pipe_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)open;
    (void)offset;
    uint32_t room = sizeof pipe.data - pipe.count;
    if (!room)
        return NODE_ERROR_WOULD_BLOCK;
    *count = size < room ? size : room;
    memcpy(pipe.data + pipe.count, data, *count);
    pipe.count += *count;
    nodetree_ready(rig.tree, &pipe.source);
    return NODE_OK;
}

static const struct nodetree_file_ops reader = {.read = pipe_read};
static const struct nodetree_file_ops writer = {.write = pipe_write};

// A stream with its own state for each fid: how often it was read.
static unsigned opens, closes;

static enum node_error count_open(void *ctx, void **open)
{
    (void)ctx;
    opens++;
    *open = calloc(1, sizeof(unsigned));
    return NODE_OK;
}

static void count_close(void *ctx, void *open)
{
    (void)ctx;
    closes++;
    free(open);
}

static enum node_error count_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                  uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)offset;
    CHECK(max);
    buffer[0] = (uint8_t)('0' + ++*(unsigned *)open);
    *count = 1;
    return NODE_OK;
}

static const struct nodetree_file_ops counting = {
    .read = count_read, .open = count_open, .close = count_close};

// Both or neither, when memory runs out.
static struct treenode *streams(void)
{
    struct treenode *root = nodetree_root(rig.tree);
    memset(&pipe, 0, sizeof pipe);
    struct treenode *r = nodetree_add_file(root, "r", &reader, nullptr);
    struct treenode *w = nodetree_add_file(root, "w", &writer, nullptr);
    if (r)
        nodetree_set_source(r, &pipe.source);
    if (w)
        nodetree_set_source(w, &pipe.source);
    return root;
}

struct pending {
    struct wire_call call;
    struct client *c;
};

// Sends what was built without waiting.
static void start(struct client *c, struct pending *p)
{
    p->c = c;
    CHECK(node_build_start(&c->b, &c->client, FOREVER, &p->call) == 0);
    node_build(&c->b);
    serve(rig.endpoint);
}

// -1 while it is held; else the error that ended the batch, or 0.
static int32_t ended(struct pending *p)
{
    struct client *c = p->c;
    int32_t status = node_batch_finish(&c->client, &p->call, &c->reply, &c->got);
    if (status == -(int32_t)VX_WOULD_BLOCK)
        return -1;
    CHECK(status == 0);
    return node_reply_error(c->got);
}

static void open_pipes(struct client *c)
{
    node_build_walk(&c->b, 0, 1, "r");
    node_build_walk(&c->b, 0, 2, "w");
    OK(c);
}

static void waiting(void)
{
    rig_up();
    struct treenode *root = streams();
    struct client *a = attach(root, ALL, 0), *b = attach(root, ALL, 0);
    open_pipes(a);
    open_pipes(b);

    node_build_read(&a->b, 1, 0, 100, 0);
    FAILS(a, NODE_ERROR_WOULD_BLOCK, 0);
    node_build_read(&a->b, 1, 0, 100, NODE_IO_FLAGS_PURE);
    OK(a);
    CHECK(read_is(a, 0, ""));
    node_build_read(&a->b, 1, 0, 100, NODE_IO_FLAGS_PURE | NODE_IO_FLAGS_WAIT);
    OK(a);

    // A held read, with work before and after it in the batch.
    struct pending first, second;
    node_build_walk(&a->b, 0, 3, "r");
    node_build_read(&a->b, 3, 0, 100, NODE_IO_FLAGS_WAIT);
    node_build_stat(&a->b, 0, 0);
    node_build_read(&a->b, 3, 0, 100, 0); // drained by then
    start(a, &first);
    CHECK(ended(&first) == -1);
    node_build_read(&b->b, 1, 0, 100, NODE_IO_FLAGS_WAIT);
    start(b, &second);
    CHECK(ended(&second) == -1);
    // The writer's source is the reader's, so both hear of it, in order.
    struct client *w = attach(root, ALL, 0);
    node_build_walk(&w->b, 0, 1, "w");
    node_build_write(&w->b, 1, 0, "hi", 2, 0);
    OK(w);
    CHECK(ended(&first) == NODE_ERROR_WOULD_BLOCK);
    CHECK(a->got->failure->index == 3 && a->got->results.count == 3 && read_is(a, 1, "hi"));
    CHECK(ended(&second) == -1);
    node_build_write(&w->b, 1, 0, "yo", 2, 0);
    OK(w);
    CHECK(ended(&second) == 0 && read_is(b, 0, "yo"));

    // A held write, for room.
    node_build_write(&a->b, 2, 0, "12345678", 8, 0);
    node_build_write(&a->b, 2, 0, "9", 1, 0);
    FAILS(a, NODE_ERROR_WOULD_BLOCK, 1);
    node_build_write(&a->b, 2, 0, "9a", 2, NODE_IO_FLAGS_WAIT);
    start(a, &first);
    CHECK(ended(&first) == -1);
    node_build_read(&b->b, 1, 0, 1, 0);
    OK(b);
    CHECK(ended(&first) == 0 && RESULT(a, 0, write)->count == 1); // a part

    // The end of a stream ends a held read with nothing.
    node_build_read(&b->b, 1, 0, 100, 0);
    OK(b);
    node_build_read(&b->b, 1, 0, 100, NODE_IO_FLAGS_WAIT);
    start(b, &second);
    CHECK(ended(&second) == -1);
    pipe.closed = true;
    nodetree_ready(rig.tree, &pipe.source);
    CHECK(ended(&second) == 0 && read_is(b, 0, ""));
    rig_down();
}

static void cancelling(void)
{
    rig_up();
    struct treenode *root = streams();
    struct client *a = attach(root, ALL, 0), *b = attach(root, ALL, 0);
    open_pipes(a);
    open_pipes(b);
    struct pending p, q;

    // Cancel: the server drops it and its copy.
    node_build_read(&a->b, 1, 0, 8, NODE_IO_FLAGS_WAIT);
    start(a, &p);
    size_t live = rig.heap.live;
    node_batch_finish(&a->client, &p.call, &a->reply, &a->got);
    wire_call_cancel(&a->client, &p.call);
    serve(rig.endpoint);
    CHECK(rig.heap.live < live);
    CHECK(!nodetree_call_gone(rig.tree, 12345));
    node_build_write(&b->b, 2, 0, "k", 1, 0);
    OK(b);
    CHECK(pipe.count == 1); // nobody took it
    node_build_read(&b->b, 1, 0, 8, 0);
    OK(b);

    // The fid is clunked under it.
    node_build_read(&a->b, 1, 0, 8, NODE_IO_FLAGS_WAIT);
    start(a, &p);
    node_build_clunk(&a->b, 1);
    OK(a);
    CHECK(ended(&p) == NODE_ERROR_INVALID);

    // The file is removed under it.
    node_build_read(&b->b, 1, 0, 8, NODE_IO_FLAGS_WAIT);
    start(b, &q);
    nodetree_remove(nodetree_at(rig.tree, "/r"));
    CHECK(ended(&q) == NODE_ERROR_NOT_FOUND);

    // The session ends: the call is dropped, the caller told.
    struct client *d = attach(root, ALL, 0);
    node_build_walk(&d->b, 0, 2, "w");
    node_build_write(&d->b, 2, 0, "12345678", 8, 0);
    node_build_write(&d->b, 2, 0, "9", 1, NODE_IO_FLAGS_WAIT);
    start(d, &p);
    nodetree_session_end(d->session);
    CHECK(node_batch_finish(&d->client, &p.call, &d->reply, &d->got) == -(int32_t)VX_CANCELED);

    // Freeing the tree drops what is held.
    node_build_write(&b->b, 2, 0, "9", 1, NODE_IO_FLAGS_WAIT);
    start(b, &q);
    nodetree_free(rig.tree);
    CHECK(!rig.heap.live);
}

// A read tried again and again keeps nothing from the tries.
static void retried(void)
{
    rig_up();
    struct treenode *root = streams();
    struct client *c = attach(root, ALL, 0);
    open_pipes(c);
    struct pending p;
    node_build_read(&c->b, 1, 0, NODE_MAX_IO, NODE_IO_FLAGS_WAIT);
    start(c, &p);
    size_t live = rig.heap.live;
    for (unsigned i = 0; i < 16; i++)
        nodetree_ready(rig.tree, &pipe.source);
    CHECK(ended(&p) == -1);
    CHECK(rig.heap.live == live);
    rig_down();
}

static void held_limit(void)
{
    rig_up();
    struct treenode *root = streams();
    struct client *c = attach(root, ALL, 0);
    open_pipes(c);
    static struct pending p[NODETREE_MAX_HELD + 1];
    for (unsigned i = 0; i <= NODETREE_MAX_HELD; i++) {
        node_build_read(&c->b, 1, 0, 1, NODE_IO_FLAGS_WAIT);
        start(c, &p[i]);
    }
    CHECK(ended(&p[NODETREE_MAX_HELD]) == NODE_ERROR_NO_SPACE);
    CHECK(ended(&p[0]) == -1);
    node_build_write(&c->b, 2, 0, "a", 1, 0);
    OK(c);
    CHECK(ended(&p[1]) == -1);
    CHECK(ended(&p[0]) == 0 && read_is(c, 0, "a"));
    rig_down();
}

static void per_open(void)
{
    rig_up();
    opens = closes = 0;
    CHECK(nodetree_add_file(nodetree_root(rig.tree), "n", &counting, nullptr));
    struct client *c = attach(nodetree_root(rig.tree), ALL, 0);
    node_build_walk(&c->b, 0, 1, "n");
    node_build_walk(&c->b, 1, 2, ""); // a second open
    node_build_read(&c->b, 1, 0, 8, 0);
    node_build_read(&c->b, 1, 0, 8, 0);
    node_build_read(&c->b, 2, 0, 8, 0);
    OK(c);
    CHECK(read_is(c, 2, "1") && read_is(c, 3, "2") && read_is(c, 4, "1") && opens == 2);
    node_build_clunk(&c->b, 1);
    OK(c);
    CHECK(closes == 1);
    rig_down();
    CHECK(closes == 2);
}

// ---- watch ----

struct seen {
    uint32_t fid;
    uint64_t seq;
    enum node_change_kind kind;
    char name[64];
};

static struct seen seen[256];
static unsigned seen_count;

static void on_changed(void *ctx, const struct node_changed_event *e)
{
    (void)ctx;
    CHECK(seen_count < 256 && e->name.count < 64);
    struct seen *s = &seen[seen_count++];
    *s = (struct seen){.fid = e->fid, .seq = e->seq, .kind = e->kind};
    memcpy(s->name, e->name.data, e->name.count);
}

static unsigned drain(struct client *c)
{
    static const struct node_event_ops ops = {on_changed};
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    seen_count = 0;
    while (nodetree_session_event(c->session, &m))
        CHECK(node_event_dispatch(&ops, nullptr, &m) == VX_OK);
    return seen_count;
}

// Keeps the events of one fid.
static void only(uint32_t fid)
{
    unsigned n = 0;
    for (unsigned i = 0; i < seen_count; i++) {
        if (seen[i].fid == fid)
            seen[n++] = seen[i];
    }
    seen_count = n;
}

static bool saw(unsigned i, uint32_t fid, enum node_change_kind kind, const char *name)
{
    return i < seen_count && seen[i].fid == fid && seen[i].kind == kind &&
           !strcmp(seen[i].name, name);
}

static void watching(void)
{
    rig_up();
    struct treenode *root = nodetree_root(rig.tree);
    CHECK(nodetree_add_client_dir(root, "t", nullptr));
    struct client *c = attach(root, ALL, 0), *w = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "t");
    node_build_watch(&c->b, 1, 0);
    OK(c);
    uint64_t at = RESULT(c, 1, watch)->seq;
    CHECK(at && !drain(c) && !c->events_pending);

    node_build_walk(&w->b, 0, 1, "t");
    node_build_create(&w->b, 1, 2, "f", NODE_KIND_FILE, true);
    OK(w);
    node_build_walk(&c->b, 1, 2, "f");
    node_build_watch(&c->b, 2, 0); // the file itself
    OK(c);
    node_build_write(&w->b, 2, 0, "x", 1, 0);
    node_build_rename(&w->b, 2, 1, "g", false);
    node_build_remove(&w->b, 2);
    OK(w);
    CHECK(c->events_pending);
    CHECK(drain(c) == 7);
    // The two watches take turns, each in order.
    CHECK(seen[0].fid != seen[1].fid && seen[2].fid != seen[3].fid);
    only(2);
    CHECK(seen_count == 2 && saw(0, 2, NODE_CHANGE_KIND_MODIFIED, "") &&
          saw(1, 2, NODE_CHANGE_KIND_REMOVED, ""));
    node_build_clunk(&c->b, 2);
    node_build_watch(&c->b, 1, at);
    OK(c);
    drain(c);
    CHECK(seen_count == 5 && saw(0, 1, NODE_CHANGE_KIND_CREATED, "f") &&
          saw(1, 1, NODE_CHANGE_KIND_MODIFIED, "f") && saw(2, 1, NODE_CHANGE_KIND_REMOVED, "f") &&
          saw(3, 1, NODE_CHANGE_KIND_CREATED, "g") && saw(4, 1, NODE_CHANGE_KIND_REMOVED, "g"));
    for (unsigned i = 1; i < 5; i++)
        CHECK(seen[i].seq > seen[i - 1].seq);

    // since replays what came after it.
    uint64_t middle = seen[2].seq;
    node_build_watch(&c->b, 1, middle);
    OK(c);
    CHECK(drain(c) == 2 && saw(0, 1, NODE_CHANGE_KIND_CREATED, "g") &&
          saw(1, 1, NODE_CHANGE_KIND_REMOVED, "g"));
    node_build_watch(&c->b, 1, at);
    OK(c);
    CHECK(drain(c) == 5);
    node_build_watch(&c->b, 1, UINT64_C(1) << 40); // another instance's
    FAILS(c, NODE_ERROR_STALE, 0);
    // The log did not yet exist: it cannot say what came between.
    node_build_walk(&c->b, 0, 3, "");
    node_build_watch(&c->b, 3, 1);
    OK(c);
    CHECK(drain(c) == 1 && saw(0, 3, NODE_CHANGE_KIND_OVERFLOW, ""));

    // At most 48 unsent: the rest are one overflow, then events come again.
    struct treenode *t = nodetree_at(rig.tree, "/t");
    for (unsigned i = 0; i < 100; i++) {
        char name[16];
        snprintf(name, sizeof name, "n%u", i);
        CHECK(nodetree_add_bytes(t, name, "", 0, 0));
    }
    drain(c);
    only(1);
    CHECK(seen_count == NODETREE_EVENT_QUEUE);
    CHECK(saw(0, 1, NODE_CHANGE_KIND_CREATED, "n0") &&
          saw(46, 1, NODE_CHANGE_KIND_CREATED, "n46") && saw(47, 1, NODE_CHANGE_KIND_OVERFLOW, ""));
    nodetree_remove(nodetree_at(rig.tree, "/t/n0"));
    drain(c);
    only(1);
    CHECK(seen_count == 1 && saw(0, 1, NODE_CHANGE_KIND_REMOVED, "n0"));
    // The log holds 64: since before that is an overflow.
    node_build_watch(&c->b, 1, at);
    OK(c);
    CHECK(drain(c) == 1 && saw(0, 1, NODE_CHANGE_KIND_OVERFLOW, ""));

    // What a service changes by hand.
    nodetree_changed(t);
    CHECK(drain(c) == 2);
    only(1);
    CHECK(seen_count == 1 && saw(0, 1, NODE_CHANGE_KIND_MODIFIED, ""));

    // Clunk, and losing read, end a watch.
    node_build_clunk(&c->b, 1);
    node_build_attenuate(&c->b, 3, 0);
    OK(c);
    nodetree_changed(t);
    nodetree_changed(root);
    CHECK(!drain(c));

    // 64 watches a session.
    for (uint32_t i = 0; i <= NODETREE_MAX_WATCHES; i++) {
        node_build_walk(&c->b, 0, 100 + i, "t");
        node_build_watch(&c->b, 100 + i, 0);
        if (i < NODETREE_MAX_WATCHES)
            OK(c);
        else
            FAILS(c, NODE_ERROR_NO_SPACE, 1);
    }
    node_build_watch(&c->b, 100, 0); // again is no more
    OK(c);
    rig_down();
}

// ---- capabilities ----

static uint32_t connected_rights;
static enum vx_status connect_status;
static uint64_t connect_ticket;

static enum vx_status connect(void *ctx, uint32_t rights, uint64_t ticket, struct handle *out)
{
    (void)ctx;
    connected_rights = rights;
    connect_ticket = ticket;
    return connect_status == VX_OK ? vx_endpoint_create(out) : connect_status;
}

static struct handle taken(struct client *c)
{
    return wire_take(&c->reply.handles, c->got->handle);
}

static void exporting(void)
{
    rig_up();
    connect_status = VX_OK;
    struct treenode *root = nodetree_root(rig.tree);
    struct treenode *d = dir(dir(root, "a"), "b");
    CHECK(nodetree_add_bytes(d, "f", "secret", 6, 0));
    CHECK(nodetree_add_bytes(root, "outside", "no", 2, 0));
    CHECK(nodetree_add_service(root, "svc", connect, nullptr));
    CHECK(nodetree_add_mount(root, "srv", connect, nullptr));
    struct client *c = attach(root, ALL, 0);
    unsigned handles = vx_fake_handles();

    node_build_walk(&c->b, 0, 1, "a/b");
    node_build_attenuate(&c->b, 1, NODE_RIGHTS_READ);
    node_build_export(&c->b, 1);
    OK(c);
    CHECK(rig.minted == 1 && !strcmp(rig.path, "/a/b") && rig.rights == NODE_RIGHTS_READ &&
          rig.from == 100);
    CHECK(!RESULT(c, 2, export)->continue_there);
    // The capability is a session confined to the directory, with those rights.
    struct handle cap = taken(c);
    CHECK(cap.value);
    struct client *other = &rig.client[rig.clients - 1];
    other->badge = cap;
    node_build_walk(&other->b, 0, 1, "f");
    node_build_read(&other->b, 1, 0, 10, 0);
    node_build_write(&other->b, 1, 0, "x", 1, 0);
    FAILS(other, NODE_ERROR_DENIED, 2);
    CHECK(read_is(other, 1, "secret"));
    node_build_walk(&other->b, 0, 2, "outside");
    FAILS(other, NODE_ERROR_NOT_FOUND, 0);
    node_build_walk(&other->b, 0, 2, "..");
    FAILS(other, NODE_ERROR_BAD_NAME, 0);

    // A service node needs attach, and gives a connection to its protocol.
    node_build_walk(&c->b, 0, 2, "svc");
    node_build_stat(&c->b, 2, 0);
    node_build_export(&c->b, 2);
    OK(c);
    CHECK(RESULT(c, 1, stat)->stat.qid.kind == NODE_KIND_SERVICE && connected_rights == ALL);
    struct handle h = taken(c);
    CHECK(h.value && !RESULT(c, 2, export)->continue_there);
    vx_close(&h);
    node_build_read(&c->b, 2, 0, 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_write(&c->b, 2, 0, "x", 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_walk(&c->b, 2, 3, "x");
    FAILS(c, NODE_ERROR_NOT_DIRECTORY, 0);
    node_build_attenuate(&c->b, 2, ALL & ~NODE_RIGHTS_ATTACH);
    node_build_export(&c->b, 2);
    FAILS(c, NODE_ERROR_DENIED, 1);

    // A mount point: continue there.
    node_build_walk(&c->b, 0, 4, "srv");
    node_build_export(&c->b, 4);
    OK(c);
    CHECK(RESULT(c, 1, export)->continue_there);
    h = taken(c);
    vx_close(&h);
    node_build_walk(&c->b, 0, 5, "srv/name");
    FAILS(c, NODE_ERROR_CROSS_DEVICE, 0);

    // One capability a reply; what ran before the failure still comes.
    node_build_export(&c->b, 1);
    node_build_export(&c->b, 1);
    FAILS(c, NODE_ERROR_INVALID, 1);
    h = taken(c);
    CHECK(h.value);
    vx_close(&h);

    rig.mint_status = VX_NO_MEMORY;
    node_build_export(&c->b, 1);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    rig.mint_status = VX_REVOKED;
    node_build_export(&c->b, 1);
    FAILS(c, NODE_ERROR_IO, 0);

    // A mint that takes a while: the batch is held, then goes on.
    rig.mint_status = VX_WOULD_BLOCK;
    struct pending p;
    node_build_export(&c->b, 1);
    node_build_stat(&c->b, 1, NODE_FIELDS_NAME);
    start(c, &p);
    CHECK(ended(&p) == -1);
    CHECK(vx_endpoint_create(&h) == VX_OK);
    nodetree_mint_done(rig.tree, rig.ticket, VX_OK, h);
    CHECK(ended(&p) == 0 && c->got->results.count == 2 && c->got->handle.slot);
    h = taken(c);
    vx_close(&h);
    node_build_export(&c->b, 1);
    start(c, &p);
    nodetree_mint_done(rig.tree, rig.ticket, VX_LIMIT, (struct handle){});
    CHECK(ended(&p) == NODE_ERROR_NO_SPACE);
    // Done after the call has gone: the handle is closed.
    node_build_export(&c->b, 1);
    start(c, &p);
    wire_call_cancel(&c->client, &p.call);
    serve(rig.endpoint);
    unsigned before = vx_fake_handles();
    CHECK(vx_endpoint_create(&h) == VX_OK);
    nodetree_mint_done(rig.tree, rig.ticket, VX_OK, h);
    CHECK(vx_fake_handles() == before);
    // And a connect.
    connect_status = VX_WOULD_BLOCK;
    node_build_walk(&c->b, 0, 6, "svc");
    node_build_export(&c->b, 6);
    start(c, &p);
    CHECK(vx_endpoint_create(&h) == VX_OK);
    nodetree_mint_done(rig.tree, connect_ticket, VX_OK, h);
    CHECK(ended(&p) == 0);
    wire_message_release(&c->reply);
    CHECK(handles <= vx_fake_handles());

    // The root's path.
    rig.mint_status = VX_OK;
    node_build_export(&c->b, 0);
    OK(c);
    CHECK(!strcmp(rig.path, "/"));
    rig_down();
}

// No minter: nothing is exported.
static void no_minter(void)
{
    rig_up();
    nodetree_free(rig.tree);
    rig.tree = nodetree_new(&(struct nodetree_config){.heap = {heap_alloc, heap_free, &rig.heap}});
    struct client *c = attach(nodetree_root(rig.tree), ALL, 0);
    node_build_export(&c->b, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    rig_down();
}

static void memory_files(void)
{
    rig_up();
    struct treenode *root = nodetree_root(rig.tree);
    static uint8_t image[16] = "image", scratch[16], grows[16];
    struct handle m;
    CHECK(vx_endpoint_create(&m) == VX_OK);
    CHECK(nodetree_add_memory(root, "image",
                              &(struct nodetree_memory){m, image, 5, 5, false, false, true}));
    CHECK(nodetree_add_memory(root, "fixed",
                              &(struct nodetree_memory){m, scratch, 8, 16, true, false, false}));
    CHECK(nodetree_add_memory(root, "grows",
                              &(struct nodetree_memory){m, grows, 0, 16, true, true, false}));
    CHECK(nodetree_add_bytes(root, "plain", "x", 1, 0));
    struct client *c = attach(root, ALL, 0);
    node_build_walk(&c->b, 0, 1, "image");
    node_build_walk(&c->b, 0, 2, "fixed");
    node_build_walk(&c->b, 0, 3, "grows");
    node_build_walk(&c->b, 0, 4, "plain");
    node_build_read(&c->b, 1, 0, 100, 0);
    OK(c);
    CHECK(read_is(c, 4, "image"));
    node_build_write(&c->b, 1, 0, "x", 1, 0);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_write(&c->b, 2, 6, "ab", 2, 0);
    OK(c);
    node_build_write(&c->b, 2, 7, "ab", 2, 0);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    static const uint64_t eight = 8, four = 4, twelve = 12, seventeen = 17;
    node_build_setstat(&c->b, 2, nullptr, nullptr, &eight);
    OK(c);
    node_build_setstat(&c->b, 2, nullptr, nullptr, &four);
    FAILS(c, NODE_ERROR_UNSUPPORTED, 0);
    node_build_write(&c->b, 3, 2, "abcd", 4, 0);
    node_build_setstat(&c->b, 3, nullptr, nullptr, &four);
    node_build_setstat(&c->b, 3, nullptr, nullptr, &twelve);
    node_build_read(&c->b, 3, 0, 100, 0);
    OK(c);
    CHECK(RESULT(c, 3, read)->data.count == 12 &&
          !memcmp(RESULT(c, 3, read)->data.data, "\0\0ab\0\0\0\0\0\0\0\0", 12));
    node_build_setstat(&c->b, 3, nullptr, nullptr, &seventeen);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);
    node_build_write(&c->b, 3, 16, "a", 1, 0);
    FAILS(c, NODE_ERROR_NO_SPACE, 0);

    const struct node_memory_reply *r;
    wire_message_release(&c->reply);
    CHECK(node_memory(&c->client, &(struct node_memory_request){1, true}, &c->reply, &r, FOREVER) ==
          0);
    struct handle h = wire_take(&c->reply.handles, r->memory);
    CHECK(h.value && r->size == 5);
    vx_close(&h);
    struct {
        uint32_t fid;
        bool executable;
        int32_t error;
    } cases[] = {
        {9, false, NODE_ERROR_INVALID},
        {0, false, NODE_ERROR_IS_DIRECTORY},
        {4, false, NODE_ERROR_UNSUPPORTED},
        {2, true, NODE_ERROR_DENIED},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++)
        CHECK(node_memory(&c->client,
                          &(struct node_memory_request){cases[i].fid, cases[i].executable},
                          &c->reply, &r, FOREVER) == cases[i].error);
    node_build_attenuate(&c->b, 1, NODE_RIGHTS_READ);
    OK(c);
    CHECK(node_memory(&c->client, &(struct node_memory_request){1, true}, &c->reply, &r, FOREVER) ==
          NODE_ERROR_DENIED);

    // Bulk rings are not built.
    struct wire_handles given = {};
    struct handle s[3];
    for (unsigned i = 0; i < 3; i++)
        CHECK(vx_endpoint_create(&s[i]) == VX_OK);
    struct node_attach_ring_request ring = {.fid = 1,
                                            .memory = wire_put(&given, s[0]),
                                            .signal = wire_put(&given, s[1]),
                                            .doorbell = wire_put(&given, s[2])};
    CHECK(node_attach_ring(&c->client, &ring, &given, &c->reply, FOREVER) ==
          NODE_ERROR_UNSUPPORTED);
    rig_down();
    vx_close(&m);
}

// ---- running out of memory ----

static void release(void *ctx)
{
    ++*(unsigned *)ctx;
}

// Uses most of the library once, whatever fails.
static void all_of_it(void)
{
    struct treenode *root = streams();
    static unsigned released;
    struct treenode *t = nodetree_add_client_dir(root, "t", nullptr);
    struct treenode *f = nodetree_add_bytes(root, "f", "x", 1, 4096);
    if (f)
        nodetree_on_free(f, release, &released);
    nodetree_add_file(root, "n", &counting, nullptr);
    struct client *c = attach(root, ALL, 0);
    if (!c->session || !t)
        return;
    static const struct node_value_boolean yes = {true};
    static const struct node_value v = {.tag = NODE_VALUE_BOOLEAN, .boolean = &yes};
    static const uint64_t size = 2000;
    node_build_walk(&c->b, 0, 1, "t");
    node_build_watch(&c->b, 1, 0);
    node_build_create(&c->b, 1, 2, "a", NODE_KIND_FILE, true);
    node_build_write(&c->b, 2, 0, "data", 4, 0);
    node_build_setattr(&c->b, 2, "k", &v);
    node_build_stat(&c->b, 2, 0xf);
    node_build_rename(&c->b, 2, 1, "b", false);
    node_build_setstat(&c->b, 2, "c", nullptr, &size);
    node_build_readdir(&c->b, 1, 0, 10, 0xf);
    node_build_export(&c->b, 2);
    node_build_walk(&c->b, 0, 3, "n");
    node_build_read(&c->b, 3, 0, 8, 0);
    node_build_walk(&c->b, 0, 4, "r");
    wire_message_release(&c->reply);
    int32_t status = node_build_call(&c->b, &c->client, &c->reply, &c->got, FOREVER);
    CHECK(status == 0 || status == -(int32_t)VX_NO_MEMORY);
    node_build(&c->b);
    node_build_walk(&c->b, 0, 5, "r");
    node_build_read(&c->b, 5, 0, 8, NODE_IO_FLAGS_WAIT);
    node_build_read(&c->b, 5, 0, 8, NODE_IO_FLAGS_WAIT);
    struct pending p;
    p.c = c;
    if (node_build_start(&c->b, &c->client, FOREVER, &p.call))
        return;
    node_build(&c->b);
    serve(rig.endpoint);
    static const uint8_t bytes[] = {'h', 'i'};
    uint32_t count;
    pipe_write(nullptr, nullptr, 0, bytes, 2, &count);
    pipe_write(nullptr, nullptr, 0, bytes, 2, &count);
    drain(c);
}

static void out_of_memory(void)
{
    for (size_t at = 1;; at++) {
        rig_up();
        nodetree_free(rig.tree);
        memset(&rig.heap, 0, sizeof rig.heap);
        rig.heap.fail_in = at;
        rig.tree = nodetree_new(&(struct nodetree_config){
            .heap = {heap_alloc, heap_free, &rig.heap}, .minter = {mint, nullptr}});
        if (rig.tree) {
            all_of_it();
            rig_down();
        }
        CHECK(!rig.heap.live);
        if (!rig.heap.failed)
            break;
        CHECK(at < 1000);
    }
}

int main(void)
{
    // The tree keeping the responders, then the carriage.
    for (unsigned i = 0; i < 2; i++) {
        rig.holds = i;
        waiting();
        cancelling();
        held_limit();
        retried();
        out_of_memory();
    }
    rig.holds = false;
    per_open();
    watching();
    exporting();
    no_minter();
    memory_files();
    out_of_memory();
    return TEST_RESULT();
}
