// SPDX-License-Identifier: BSD-2-Clause
// The export's server against a tree made here, which counts every node it is
// asked to bind so that none is lost and none is used after its end.
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <nineexport/nineexport.h>

// ---- the tree ----

//   /            1
//   /readme      2  "hello, world\n"
//   /dir         3
//   /dir/deep    4
//   /dir/deep/f  5
//   /stream      6  has nothing yet
static const struct node {
    const char *name, *contents;
    unsigned parent;
    bool dir;
} nodes[] = {
    {}, // none
    {"", nullptr, 0, true},
    {"readme", "hello, world\n", 1, false},
    {"dir", nullptr, 1, true},
    {"deep", nullptr, 3, true},
    {"f", "deep\n", 4, false},
    {"stream", nullptr, 1, false},
};
#define NODES (sizeof nodes / sizeof *nodes)
#define BOUND 256

static unsigned bound[BOUND]; // by node number: the tree's node, 0 free
static bool taken[BOUND];
static unsigned held;
static bool exhausted;

static uint32_t node_new(void *ctx)
{
    (void)ctx;
    for (unsigned i = 2; !exhausted && i < BOUND; i++) {
        if (!taken[i]) {
            taken[i] = true;
            bound[i] = 0;
            held++;
            return i;
        }
    }
    return 0;
}

static void node_drop(void *ctx, uint32_t n)
{
    (void)ctx;
    CHECK(n > 1 && n < BOUND && taken[n]);
    taken[n] = false;
    held--;
}

static struct ninep_qid qid_of(unsigned i)
{
    return (struct ninep_qid){nodes[i].dir ? NINEP_QTDIR : 0, 0, i};
}

static struct ninep_str str(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

static struct nx_answer answer;

// Does what a call asks, as the tree behind an export would.
static void serve(const struct nx_request *r)
{
    memset(&answer, 0, sizeof answer);
    CHECK(taken[r->node]);
    unsigned at = bound[r->node];
    if (r->call == NX_WALK) {
        CHECK(taken[r->to]);
        for (unsigned i = 0; i < r->nnames; i++) {
            CHECK(r->names[i].n && !memchr(r->names[i].s, '/', r->names[i].n));
            CHECK(!(r->names[i].n == 2 && !memcmp(r->names[i].s, "..", 2)));
            unsigned next = 0;
            for (unsigned k = 2; k < NODES; k++) {
                if (nodes[k].parent == at && strlen(nodes[k].name) == r->names[i].n &&
                    !memcmp(nodes[k].name, r->names[i].s, r->names[i].n))
                    next = k;
            }
            if (!next) {
                answer.error = NODE_ERROR_NOT_FOUND;
                return;
            }
            at = next;
        }
        bound[r->to] = at;
        answer.qid = qid_of(at);
        return;
    }
    CHECK(at);
    const char *c = nodes[at].contents;
    if (r->call == NX_STAT) {
        answer.entry = (struct nx_entry){.qid = qid_of(at), .length = c ? strlen(c) : 0};
    } else if (r->call == NX_READ) {
        if (!c) {
            answer.error = NODE_ERROR_WOULD_BLOCK;
        } else if (r->offset < strlen(c)) {
            answer.data = (const uint8_t *)c + r->offset;
            size_t left = strlen(c) - r->offset;
            answer.length = left < r->count ? left : r->count;
        }
    } else {
        bool after = !r->cursor;
        for (unsigned k = 2; k < NODES && answer.count < r->count; k++) {
            if (nodes[k].parent != at)
                continue;
            if (after)
                answer.entries[answer.count++] =
                    (struct nx_entry){.name = str(nodes[k].name), .qid = qid_of(k)};
            after |= k == r->cursor;
        }
    }
}

// ---- the client ----

static struct nx x;
static uint8_t out[NX_MSIZE], in[NX_MSIZE];
static struct ninep_msg reply;

static void begin(uint32_t msize_wanted);

// A message served to its reply. False: the connection is over.
static bool exchange(const uint8_t *message, size_t n)
{
    size_t length = 0;
    struct nx_request r;
    enum nx_step step = nx_message(&x, message, n, out, &length, &r);
    for (unsigned calls = 0; step == NX_CALL; calls++) {
        CHECK(calls <= NINEP_WALK_MAX);
        serve(&r);
        step = nx_answer(&x, &answer, out, &length, &r);
    }
    if (step == NX_CLOSE)
        return false;
    CHECK(length <= NX_MSIZE);
    CHECK(ninep_decode(out, length, &reply) == NINEP_OK);
    return true;
}

static uint8_t ask(struct ninep_msg m)
{
    size_t n = ninep_encode(&m, in, sizeof in);
    CHECK(n);
    CHECK(exchange(in, n));
    CHECK(reply.tag == m.tag);
    return reply.type;
}

static void begin(uint32_t msize_wanted)
{
    nx_reset(&x);
    CHECK(!held);
    static const struct nx_config config = {.node_new = node_new, .node_drop = node_drop};
    taken[1] = true;
    bound[1] = 1;
    nx_init(&x, &config, 1, qid_of(1));
    CHECK(ask((struct ninep_msg){.type = NINEP_TVERSION,
                                 .tag = NINEP_NOTAG,
                                 .msize = msize_wanted,
                                 .version = str("9P2000.vx")}) == NINEP_RVERSION);
    CHECK(reply.version.n == 6 && !memcmp(reply.version.s, "9P2000", 6));
    CHECK(ask((struct ninep_msg){
              .type = NINEP_TATTACH, .fid = 0, .afid = NINEP_NOFID, .uname = str("u")}) ==
          NINEP_RATTACH);
    CHECK(reply.qid.path == 1);
}

// walk fid newfid "a/b/c"
static uint8_t walk(uint32_t fid, uint32_t newfid, const char *path)
{
    struct ninep_msg m = {.type = NINEP_TWALK, .fid = fid, .newfid = newfid};
    while (*path) {
        size_t n = strcspn(path, "/");
        m.wname[m.nwname++] = (struct ninep_str){path, (uint16_t)n};
        path += n + (path[n] == '/');
    }
    return ask(m);
}

static bool error_is(const char *s)
{
    return reply.type == NINEP_RERROR && reply.ename.n == strlen(s) &&
           !memcmp(reply.ename.s, s, reply.ename.n);
}

static uint8_t simple(uint8_t type, uint32_t fid)
{
    return ask((struct ninep_msg){.type = type, .fid = fid, .tag = 3});
}

static uint8_t read_at(uint32_t fid, uint64_t offset, uint32_t count)
{
    return ask((struct ninep_msg){
        .type = NINEP_TREAD, .fid = fid, .offset = offset, .count = count, .tag = 4});
}

static void test_walk_and_read(void)
{
    begin(8192);
    CHECK(walk(0, 1, "dir/deep/f") == NINEP_RWALK && reply.nwqid == 3);
    CHECK(reply.wqid[0].path == 3 && reply.wqid[2].path == 5);
    CHECK(simple(NINEP_TOPEN, 1) == NINEP_ROPEN && reply.iounit == 8192 - NINEP_IOHDR);
    CHECK(read_at(1, 0, 100) == NINEP_RREAD && reply.count == 5 &&
          !memcmp(reply.data, "deep\n", 5));
    CHECK(read_at(1, 5, 100) == NINEP_RREAD && !reply.count);
    CHECK(simple(NINEP_TSTAT, 1) == NINEP_RSTAT);
    CHECK(reply.stat.length == 5 && reply.stat.mode == 0664 && reply.stat.name.s[0] == 'f');
    // A walk from an open fid, and onto one in use, are refused.
    walk(1, 2, "");
    CHECK(reply.type == NINEP_RERROR);
    walk(0, 1, "dir");
    CHECK(error_is("duplicate fid"));

    // Part of the names: what was reached, and no new fid.
    CHECK(walk(0, 2, "dir/nothing/f") == NINEP_RWALK && reply.nwqid == 1);
    CHECK(simple(NINEP_TSTAT, 2) == NINEP_RERROR && error_is("unknown fid"));
    walk(0, 2, "nothing");
    CHECK(error_is("file does not exist"));
    walk(0, 2, "readme/x");
    CHECK(reply.type == NINEP_RWALK && reply.nwqid == 1);

    // A stream with nothing: the read ends at once.
    CHECK(walk(0, 3, "stream") == NINEP_RWALK && simple(NINEP_TOPEN, 3) == NINEP_ROPEN);
    CHECK(read_at(3, 0, 10) == NINEP_RREAD && !reply.count);

    CHECK(ask((struct ninep_msg){.type = NINEP_TFLUSH, .tag = 9, .oldtag = 4}) == NINEP_RFLUSH);
}

static void test_dotdot(void)
{
    begin(8192);
    // ".." at the root stays there: no number of them leaves the export.
    CHECK(walk(0, 1, "../../../..") == NINEP_RWALK && reply.nwqid == 4);
    for (unsigned i = 0; i < 4; i++)
        CHECK(reply.wqid[i].path == 1);
    CHECK(walk(1, 2, "../readme") == NINEP_RWALK && reply.wqid[1].path == 2);
    CHECK(walk(0, 3, "dir/deep/../deep/../../readme") == NINEP_RWALK && reply.nwqid == 7);
    CHECK(reply.wqid[2].path == 3 && reply.wqid[6].path == 2);
    CHECK(walk(0, 4, "dir/deep") == NINEP_RWALK && walk(4, 4, "..") == NINEP_RWALK);
    CHECK(reply.wqid[0].path == 3);
    CHECK(simple(NINEP_TSTAT, 4) == NINEP_RSTAT && reply.stat.name.n == 3);
    // Names that are not names.
    struct ninep_msg m = {.type = NINEP_TWALK, .fid = 0, .newfid = 9, .nwname = 1};
    static const char *const bad[] = {".", "", "dir/deep", "/"};
    for (unsigned i = 0; i < 4; i++) {
        m.wname[0] = str(bad[i]);
        CHECK(ask(m) == NINEP_RERROR && error_is("bad file name"));
    }
}

static void test_read_only(void)
{
    begin(8192);
    CHECK(walk(0, 1, "readme") == NINEP_RWALK);
    for (uint8_t mode = 1; mode; mode <<= 1) {
        CHECK(ask((struct ninep_msg){.type = NINEP_TOPEN, .fid = 1, .mode = mode}) == NINEP_RERROR);
        CHECK(error_is("read only file system"));
    }
    CHECK(ask((struct ninep_msg){
              .type = NINEP_TWRITE, .fid = 1, .count = 1, .data = (const uint8_t *)"x"}) ==
          NINEP_RERROR);
    CHECK(error_is("read only file system"));
    CHECK(ask((struct ninep_msg){.type = NINEP_TCREATE, .fid = 0, .name = str("n")}) ==
          NINEP_RERROR);
    CHECK(ask((struct ninep_msg){.type = NINEP_TWSTAT, .fid = 1}) == NINEP_RERROR);
    CHECK(simple(NINEP_TREMOVE, 1) == NINEP_RERROR && error_is("read only file system"));
    CHECK(simple(NINEP_TSTAT, 1) == NINEP_RERROR && error_is("unknown fid"));
    // Auth, and an attach of another tree.
    CHECK(simple(NINEP_TAUTH, 0) == NINEP_RERROR);
    CHECK(ask((struct ninep_msg){
              .type = NINEP_TATTACH, .fid = 7, .afid = NINEP_NOFID, .aname = str("factotum")}) ==
          NINEP_RERROR);
    CHECK(error_is("permission denied"));
}

// A directory read, an entry or two at a time.
static void test_directory(void)
{
    static const uint32_t counts[] = {70, 100, 8192};
    for (unsigned c = 0; c < 3; c++) {
        begin(8192);
        CHECK(walk(0, 1, "") == NINEP_RWALK && simple(NINEP_TOPEN, 1) == NINEP_ROPEN);
        uint64_t offset = 0;
        unsigned entries = 0;
        for (unsigned round = 0; round < 10; round++) {
            CHECK(read_at(1, offset, counts[c]) == NINEP_RREAD);
            if (!reply.count)
                break;
            CHECK(reply.count <= counts[c]);
            for (size_t at = 0; at < reply.count;) {
                struct ninep_stat s;
                size_t n = ninep_stat_decode(reply.data + at, reply.count - at, &s);
                CHECK(n);
                if (!n)
                    break;
                at += n;
                entries++;
            }
            offset += reply.count;
        }
        CHECK(entries == 3);
        CHECK(read_at(1, 3, 100) == NINEP_RERROR);                // not where it was
        CHECK(read_at(1, 0, 10) == NINEP_RERROR);                 // not one fits
        CHECK(read_at(1, 0, 8192) == NINEP_RREAD && reply.count); // from the start again
    }
}

static void test_limits_and_versions(void)
{
    begin(8192);
    // Every fid, and then no more.
    for (unsigned i = 1; i < NX_FIDS; i++)
        CHECK(walk(0, i, "dir") == NINEP_RWALK);
    CHECK(held == NX_FIDS);
    walk(0, 1000, "dir");
    CHECK(error_is("no space left on device"));
    CHECK(held == NX_FIDS);
    CHECK(simple(NINEP_TCLUNK, 5) == NINEP_RCLUNK && held == NX_FIDS - 1);
    // No node numbers left.
    exhausted = true;
    walk(0, 1000, "dir");
    CHECK(error_is("no space left on device"));
    exhausted = false;
    // A Tversion ends every fid.
    CHECK(ask((struct ninep_msg){.type = NINEP_TVERSION, .msize = 300, .version = str("9P2000")}) ==
          NINEP_RVERSION);
    CHECK(!held && reply.msize == 300);
    CHECK(simple(NINEP_TSTAT, 0) == NINEP_RERROR);
    CHECK(ask((struct ninep_msg){.type = NINEP_TVERSION, .msize = 100, .version = str("9P2000")}) ==
          NINEP_RERROR);
    begin(UINT32_MAX);
    CHECK(x.msize == NX_MSIZE);

    // Deeper than an export goes.
    begin(8192);
    for (unsigned i = 0; i < NX_DEPTH; i++)
        CHECK(walk(0, 100 + i, "dir/..") == NINEP_RWALK);
}

// A reply, before a version, or a second message during a call: the end.
static void test_close(void)
{
    nx_reset(&x);
    static const struct nx_config config = {.node_new = node_new, .node_drop = node_drop};
    nx_init(&x, &config, 1, qid_of(1));
    size_t length;
    struct nx_request r;
    struct ninep_msg m = {.type = NINEP_TSTAT, .fid = 0};
    size_t n = ninep_encode(&m, in, sizeof in);
    CHECK(nx_message(&x, in, n, out, &length, &r) == NX_CLOSE);
    CHECK(nx_message(&x, in, n - 1, out, &length, &r) == NX_CLOSE);
    begin(8192);
    m = (struct ninep_msg){.type = NINEP_RCLUNK};
    n = ninep_encode(&m, in, sizeof in);
    CHECK(!exchange(in, n));
    // Reset with a walk and an attach in flight leaves no node behind.
    m = (struct ninep_msg){.type = NINEP_TWALK,
                           .fid = 0,
                           .newfid = 1,
                           .nwname = 2,
                           .wname = {str("dir"), str("deep")}};
    n = ninep_encode(&m, in, sizeof in);
    CHECK(nx_message(&x, in, n, out, &length, &r) == NX_CALL);
    CHECK(nx_message(&x, in, n, out, &length, &r) == NX_CLOSE);
    serve(&r);
    CHECK(nx_answer(&x, &answer, out, &length, &r) == NX_CALL);
    nx_reset(&x);
    CHECK(!held);
    m = (struct ninep_msg){.type = NINEP_TATTACH, .fid = 5, .afid = NINEP_NOFID};
    n = ninep_encode(&m, in, sizeof in);
    CHECK(nx_message(&x, in, n, out, &length, &r) == NX_CALL);
    nx_reset(&x);
    CHECK(!held);
}

static uint64_t seed = UINT64_C(0x123456789abcdef);

static uint64_t draw(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

// Messages that are nearly right, and answers that are errors: no node is lost
// or used after its end, and no reply is bigger than it may be.
static void test_fuzz(void)
{
    static const char *const names[] = {"..", "dir", "deep", "f", "readme", "stream", "x", "."};
    begin(8192);
    for (unsigned round = 0; round < 200000; round++) {
        static const uint8_t types[] = {NINEP_TWALK,  NINEP_TWALK,    NINEP_TWALK,   NINEP_TOPEN,
                                        NINEP_TREAD,  NINEP_TREAD,    NINEP_TSTAT,   NINEP_TCLUNK,
                                        NINEP_TWRITE, NINEP_TVERSION, NINEP_TATTACH, NINEP_TFLUSH};
        struct ninep_msg m = {.type = types[draw() % sizeof types],
                              .fid = (uint32_t)(draw() % 8),
                              .newfid = (uint32_t)(draw() % 8),
                              .afid = NINEP_NOFID,
                              .msize = (uint32_t)(draw() % 9000),
                              .version = str("9P2000"),
                              .data = in + sizeof in / 2, // of a Twrite
                              .mode = draw() % 16 ? 0 : 1,
                              .offset = draw() % 3 ? 0 : draw() % 200,
                              .count = (uint32_t)(draw() % 400)};
        if (m.type == NINEP_TVERSION && draw() % 20)
            m.type = NINEP_TATTACH;
        if (m.type == NINEP_TWALK) {
            m.nwname = (uint16_t)(draw() % 6);
            for (unsigned i = 0; i < m.nwname; i++)
                m.wname[i] = str(names[draw() % 8]);
        }
        size_t n = ninep_encode(&m, in, sizeof in);
        if (draw() % 32 == 0) {
            size_t where = draw() % n;
            in[where] ^= (uint8_t)(1u << draw() % 8);
        }
        size_t length = 0;
        struct nx_request r;
        enum nx_step step = nx_message(&x, in, n, out, &length, &r);
        while (step == NX_CALL) {
            serve(&r);
            if (draw() % 16 == 0)
                answer.error = (int32_t)(draw() % 20);
            step = nx_answer(&x, &answer, out, &length, &r);
        }
        if (step == NX_CLOSE) {
            begin(8192);
            continue;
        }
        CHECK(length >= NINEP_HEADER && length <= NX_MSIZE);
        CHECK(held <= NX_FIDS);
        if (vx_test_failures)
            break;
    }
    nx_reset(&x);
    CHECK(!held);
}

int main(void)
{
    test_walk_and_read();
    test_dotdot();
    test_read_only();
    test_directory();
    test_limits_and_versions();
    test_close();
    test_fuzz();
    return TEST_RESULT();
}
