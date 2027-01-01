// SPDX-License-Identifier: BSD-2-Clause
// An imported tree end to end, on the host: calls on a node tree, the mirror of
// lib/nineimport, lib/nineclient, and lib/nineexport as the server.
#include <nineexport/nineexport.h>
#include <nineimport/nineimport.h>
#include "../../m3/node/rig.h"

// ---- the remote tree ----

enum { BIG = 40000 };
static uint8_t big[BIG];

//   /  1,  /readme 2,  /dir 3,  /dir/f 4,  /big 5
static struct remote {
    const char *name;
    const uint8_t *data;
    size_t size;
    unsigned parent;
    bool dir, gone;
} remote[] = {
    {},
    {"", nullptr, 0, 0, true, false},
    {"readme", (const uint8_t *)"hello, world\n", 13, 1, false, false},
    {"dir", nullptr, 0, 1, true, false},
    {"f", (const uint8_t *)"deep\n", 5, 3, false, false},
    {"big", big, BIG, 1, false, false},
};
#define REMOTE (sizeof remote / sizeof *remote)

static unsigned bound[512];
static uint32_t next_node = 2;

static uint32_t node_new(void *ctx)
{
    (void)ctx;
    CHECK(next_node < 512);
    return next_node++;
}

static void node_drop(void *ctx, uint32_t n)
{
    (void)ctx;
    bound[n] = 0;
}

static struct ninep_qid qid_of(unsigned i)
{
    return (struct ninep_qid){remote[i].dir ? NINEP_QTDIR : 0, 0, i};
}

static struct nx nx;

static void serve_nx(const struct nx_request *r, struct nx_answer *a)
{
    memset(a, 0, sizeof *a);
    unsigned at = bound[r->node];
    if (r->call == NX_WALK) {
        for (unsigned i = 0; i < r->nnames; i++) {
            unsigned next = 0;
            for (unsigned k = 2; k < REMOTE; k++) {
                if (!remote[k].gone && remote[k].parent == at &&
                    strlen(remote[k].name) == r->names[i].n &&
                    !memcmp(remote[k].name, r->names[i].s, r->names[i].n))
                    next = k;
            }
            if (!next) {
                a->error = NODE_ERROR_NOT_FOUND;
                return;
            }
            at = next;
        }
        bound[r->to] = at;
        a->qid = qid_of(at);
    } else if (r->call == NX_STAT) {
        a->entry = (struct nx_entry){.qid = qid_of(at), .length = remote[at].size};
    } else if (r->call == NX_READ) {
        if (r->offset < remote[at].size) {
            a->data = remote[at].data + r->offset;
            size_t left = remote[at].size - r->offset;
            a->length = left < r->count ? left : r->count;
        }
    } else {
        bool after = !r->cursor;
        for (unsigned k = 2; k < REMOTE && a->count < r->count; k++) {
            if (remote[k].parent != at || remote[k].gone)
                continue;
            if (after)
                a->entries[a->count++] =
                    (struct nx_entry){.name = {remote[k].name, (uint16_t)strlen(remote[k].name)},
                                      .qid = qid_of(k),
                                      .length = remote[k].size};
            after |= k == r->cursor;
        }
    }
}

// ---- the connection ----

static struct nc client;
static struct ni *ni;
static unsigned kicks, messages;
static bool dialled;

static void kick(void *ctx)
{
    (void)ctx;
    kicks++;
}

static void nx_fresh(void)
{
    static const struct nx_config config = {.node_new = node_new, .node_drop = node_drop};
    bound[1] = 1;
    nx_init(&nx, &config, 1, qid_of(1));
}

// Serves one message of the client's; false when it has none.
static bool one(void)
{
    static uint8_t message[NC_MSIZE], reply[NX_MSIZE];
    size_t n = dialled ? nc_next(&client, message) : 0;
    if (!n)
        return false;
    messages++;
    size_t length = 0;
    struct nx_request r;
    static struct nx_answer a;
    enum nx_step step = nx_message(&nx, message, n, reply, &length, &r);
    while (step == NX_CALL) {
        serve_nx(&r, &a);
        step = nx_answer(&nx, &a, reply, &length, &r);
    }
    CHECK(step == NX_REPLY);
    struct nc_done done;
    enum nc_result result = nc_receive(&client, reply, length, &done);
    CHECK(result != NC_BROKEN);
    if (result == NC_ATTACHED)
        ni_connected(ni, &client);
    else if (result == NC_DONE)
        ni_done(ni, &done);
    return true;
}

static void pump(void)
{
    for (unsigned i = 0; one(); i++)
        CHECK(i < 1000);
}

static void dial(void)
{
    nx_fresh();
    nc_init(&client);
    dialled = true;
    pump();
    CHECK(nc_ready(&client));
}

// ---- calls ----

static struct client *c;
static struct wire_call call;

static void start(void)
{
    wire_message_release(&c->reply);
    CHECK(node_build_start(&c->b, &c->client, FOREVER, &call) == 0);
    node_build(&c->b);
    serve(rig.endpoint);
}

// WOULD_BLOCK negated while it is held; else as go().
static int32_t finish(void)
{
    int32_t status = node_batch_finish(&c->client, &call, &c->reply, &c->got);
    if (status)
        return status < 0 ? status : -1000;
    return node_reply_error(c->got);
}

#define HELD_NOW() CHECK(finish() == -(int32_t)VX_WOULD_BLOCK)

// Sends, serves until it is answered.
static int32_t run(void)
{
    start();
    pump();
    return finish();
}

static void up(void)
{
    rig_up();
    dialled = false;
    next_node = 2;
    struct treenode *n = dir(nodetree_root(rig.tree), "n");
    const struct ni_config config = {.heap = {heap_alloc, heap_free, &rig.heap}, .kick = kick};
    ni = ni_new(&config, rig.tree, n, "host");
    CHECK(ni);
    CHECK(!ni_new(&config, rig.tree, n, "host")); // the name is taken
    c = attach(nodetree_root(rig.tree), ALL, 0);
}

static void down(void)
{
    if (ni)
        ni_remove(ni);
    ni = nullptr;
    rig_down();
}

static bool listed(unsigned i, const char *name)
{
    const struct node_outcome_readdir *d = RESULT(c, i, readdir);
    for (uint32_t k = 0; k < d->entries.count; k++) {
        if (string_is(d->entries.data[k].name, name))
            return true;
    }
    return false;
}

static void reading(void)
{
    up();
    // Before there is a connection.
    node_build_walk(&c->b, 0, 1, "n/host/readme");
    CHECK(run() == NODE_ERROR_DISCONNECTED);
    dial();

    node_build_walk(&c->b, 0, 1, "n/host/dir/f");
    node_build_stat(&c->b, 1, NODE_FIELDS_SIZE);
    node_build_read(&c->b, 1, 0, 100, 0);
    start();
    HELD_NOW(); // nothing has been asked of the server yet
    pump();
    CHECK(finish() == 0);
    CHECK(RESULT(c, 1, stat)->stat.size == 5 && read_is(c, 2, "deep\n"));

    // A pure read is answered with the bytes too, not with none.
    node_build_read(&c->b, 1, 0, 100, NODE_IO_FLAGS_PURE);
    start();
    pump();
    CHECK(finish() == 0 && read_is(c, 0, "deep\n"));

    node_build_walk(&c->b, 0, 2, "n/host");
    node_build_readdir(&c->b, 2, 0, 100, NODE_FIELDS_NAME);
    CHECK(run() == 0);
    CHECK(listed(1, "readme") && listed(1, "dir") && listed(1, "big") &&
          RESULT(c, 1, readdir)->entries.count == 3);

    // Past what one read of the server gives, and from the middle.
    node_build_walk(&c->b, 0, 3, "n/host/big");
    CHECK(run() == 0);
    uint64_t at = 0;
    while (at < BIG) {
        node_build_read(&c->b, 3, at, 32768, 0);
        CHECK(run() == 0);
        const struct wire_bytes *d = &RESULT(c, 0, read)->data;
        CHECK(d->count && d->count <= NC_IO && !memcmp(d->data, big + at, d->count));
        at += d->count;
    }
    node_build_read(&c->b, 3, BIG, 32768, 0);
    CHECK(run() == 0 && !RESULT(c, 0, read)->data.count);

    // Read-only: nothing changes it.
    node_build_write(&c->b, 3, 0, "x", 1, 0);
    CHECK(run() == NODE_ERROR_DENIED);
    node_build_walk(&c->b, 0, 4, "n/host");
    node_build_create(&c->b, 4, 5, "new", NODE_KIND_FILE, false);
    CHECK(run() == NODE_ERROR_DENIED);
    node_build_remove(&c->b, 3);
    CHECK(run() == NODE_ERROR_DENIED);
    node_build_watch(&c->b, 4, 0);
    CHECK(run() == NODE_ERROR_UNSUPPORTED);

    // A walk asks again: what has gone has gone, and its fids say so.
    node_build_walk(&c->b, 0, 6, "n/host/readme");
    CHECK(run() == 0);
    remote[2].gone = true;
    node_build_walk(&c->b, 0, 7, "n/host/readme");
    CHECK(run() == NODE_ERROR_NOT_FOUND);
    node_build_read(&c->b, 6, 0, 10, 0);
    CHECK(run() == NODE_ERROR_DISCONNECTED);
    remote[2].gone = false;
    node_build_walk(&c->b, 0, 7, "n/host/readme");
    node_build_read(&c->b, 7, 0, 100, 0);
    CHECK(run() == 0 && read_is(c, 1, "hello, world\n"));
    down();
}

static void losing(void)
{
    up();
    dial();
    node_build_walk(&c->b, 0, 1, "n/host/readme");
    node_build_walk(&c->b, 0, 2, "n/host");
    CHECK(run() == 0);

    // A read held when the connection goes.
    node_build_read(&c->b, 1, 0, 100, 0);
    start();
    HELD_NOW();
    ni_lost(ni);
    CHECK(finish() == NODE_ERROR_DISCONNECTED);
    // And a walk.
    dial();
    node_build_walk(&c->b, 0, 3, "n/host/dir/f");
    start();
    HELD_NOW();
    CHECK(one()); // part of the way
    ni_lost(ni);
    CHECK(finish() == NODE_ERROR_DISCONNECTED);

    // The old fid stays gone; the root answers again once dialled.
    node_build_read(&c->b, 1, 0, 10, 0);
    CHECK(run() == NODE_ERROR_DISCONNECTED);
    node_build_readdir(&c->b, 2, 0, 10, 0);
    CHECK(run() == NODE_ERROR_DISCONNECTED);
    dial();
    node_build_readdir(&c->b, 2, 0, 10, 0);
    CHECK(run() == 0 && RESULT(c, 0, readdir)->entries.count == 3);
    node_build_walk(&c->b, 0, 4, "n/host/readme");
    node_build_read(&c->b, 4, 0, 100, 0);
    CHECK(run() == 0 && read_is(c, 1, "hello, world\n"));

    // Lost after every message of a long exchange: nothing leaks or hangs.
    for (unsigned after = 0;; after++) {
        ni_lost(ni);
        dial();
        node_build_walk(&c->b, 0, 100 + after, "n/host/dir/f");
        node_build_read(&c->b, 100 + after, 0, 100, 0);
        start();
        unsigned served = 0;
        while (served < after && one())
            served++;
        int32_t e = finish();
        if (served < after) {
            CHECK(e == 0);
            break;
        }
        if (e == 0)
            break;
        CHECK(e == -(int32_t)VX_WOULD_BLOCK);
        ni_lost(ni);
        CHECK(finish() == NODE_ERROR_DISCONNECTED);
    }

    // Unimported with a call held.
    node_build_walk(&c->b, 0, 5, "n/host/big");
    start();
    HELD_NOW();
    ni_remove(ni);
    ni = nullptr;
    dialled = false;
    int32_t removed = finish();
    CHECK(removed == NODE_ERROR_DISCONNECTED || removed == NODE_ERROR_NOT_FOUND);
    node_build_walk(&c->b, 0, 6, "n/host");
    CHECK(run() == NODE_ERROR_NOT_FOUND);
    down();
}

// More at once than there are jobs: all are answered.
static void crowd(void)
{
    up();
    dial();
    static struct client *many[SESSIONS - 1];
    static struct wire_call calls[SESSIONS - 1];
    unsigned count = SESSIONS - 1 - rig.clients;
    for (unsigned i = 0; i < count; i++) {
        many[i] = attach(nodetree_root(rig.tree), ALL, 0);
        node_build_walk(&many[i]->b, 0, 1, i % 2 ? "n/host/dir/f" : "n/host/readme");
        node_build_read(&many[i]->b, 1, 0, 100, 0);
        CHECK(node_build_start(&many[i]->b, &many[i]->client, FOREVER, &calls[i]) == 0);
        node_build(&many[i]->b);
        serve(rig.endpoint);
    }
    pump();
    for (unsigned i = 0; i < count; i++) {
        CHECK(node_batch_finish(&many[i]->client, &calls[i], &many[i]->reply, &many[i]->got) == 0);
        CHECK(!node_reply_error(many[i]->got));
        CHECK(read_is(many[i], 1, i % 2 ? "deep\n" : "hello, world\n"));
        wire_message_release(&many[i]->reply);
    }
    down();
}

int main(void)
{
    for (unsigned i = 0; i < BIG; i++)
        big[i] = (uint8_t)(i * 7 + i / 251);
    reading();
    losing();
    crowd();
    CHECK(kicks && messages);
    (void)go; // the rig's: calls here are held, so they are started
    return TEST_RESULT();
}
