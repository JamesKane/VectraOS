// SPDX-License-Identifier: BSD-2-Clause
// The 9P client against a server made here, which is honest until it is told to
// lie: each way a server can say more than was asked, and random damage to
// every reply.
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <nineclient/nineclient.h>

static struct nc c;
static uint8_t out[NC_MSIZE], in[NC_MSIZE];

static struct ninep_str str(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

static struct ninep_qid qid(bool dir, uint64_t path)
{
    return (struct ninep_qid){dir ? NINEP_QTDIR : 0, 0, path};
}

static size_t entry(uint8_t *at, size_t room, const char *name, bool dir, uint64_t path)
{
    const struct ninep_stat s = {.qid = qid(dir, path),
                                 .mode = dir ? NINEP_DMDIR | 0775u : 0664u,
                                 .length = dir ? 0 : 5,
                                 .name = str(name),
                                 .uid = str("none"),
                                 .gid = str("none"),
                                 .muid = str("none")};
    return ninep_stat_encode(&s, at, room);
}

static uint8_t listing[1024];

// The honest reply to one request. A file holds "hello"; a directory two
// entries; a walk succeeds, to a file if its last name is "f".
static size_t answer(const uint8_t *request, size_t n, uint8_t *reply)
{
    struct ninep_msg m, r = {};
    CHECK(ninep_decode(request, n, &m) == NINEP_OK);
    r.tag = m.tag;
    r.type = (uint8_t)(m.type + 1);
    static bool file_open[NC_FIDS];
    switch (m.type) {
    case NINEP_TVERSION:
        r.msize = m.msize;
        r.version = str(NINEP_VERSION);
        break;
    case NINEP_TATTACH:
        r.qid = qid(true, 1);
        break;
    case NINEP_TWALK:
        CHECK(m.newfid < NC_FIDS && m.fid == 0);
        r.nwqid = m.nwname;
        for (unsigned i = 0; i < m.nwname; i++)
            r.wqid[i] = qid(m.wname[i].n != 1 || m.wname[i].s[0] != 'f', 2 + i);
        file_open[m.newfid] = m.nwname && !(r.wqid[m.nwname - 1].type & NINEP_QTDIR);
        break;
    case NINEP_TOPEN:
        r.qid = qid(!file_open[m.fid], 2);
        break;
    case NINEP_TREAD: {
        size_t k = 0;
        if (file_open[m.fid]) {
            if (m.offset < 5) {
                r.data = (const uint8_t *)"hello" + m.offset;
                r.count = 5 - (uint32_t)m.offset < m.count ? 5 - (uint32_t)m.offset : m.count;
            }
        } else {
            k = entry(listing, sizeof listing, "a", false, 10);
            k += entry(listing + k, sizeof listing - k, "b", true, 11);
            if (!m.offset) {
                r.data = listing;
                r.count = (uint32_t)k;
            }
        }
        if (!r.data)
            r.data = reply;
        break;
    }
    default:
        break;
    }
    size_t k = ninep_encode(&r, reply, NC_MSIZE);
    CHECK(k);
    return k;
}

// Serves until a job ends, or the client breaks or has nothing to say.
static enum nc_result run(struct nc_done *done)
{
    for (unsigned i = 0; i < 100; i++) {
        size_t n = nc_next(&c, out);
        if (!n)
            return NC_MORE;
        size_t k = answer(out, n, in);
        enum nc_result r = nc_receive(&c, in, k, done);
        if (r != NC_MORE)
            return r;
    }
    CHECK(!"the exchange did not end");
    return NC_MORE;
}

static void connect(void)
{
    struct nc_done done;
    nc_init(&c);
    CHECK(!nc_list(&c, "", 0, 1)); // not yet
    CHECK(run(&done) == NC_ATTACHED && nc_ready(&c));
}

// The request waiting to be answered.
static struct ninep_msg asked(void)
{
    struct ninep_msg m = {};
    size_t n = nc_next(&c, out);
    CHECK(n && ninep_decode(out, n, &m) == NINEP_OK);
    return m;
}

static enum nc_result tell(struct ninep_msg m)
{
    struct nc_done done;
    size_t n = ninep_encode(&m, in, sizeof in);
    CHECK(n);
    return nc_receive(&c, in, n, &done);
}

static void honest(void)
{
    struct nc_done done;
    connect();
    CHECK(nc_list(&c, "", 0, 7));
    CHECK(run(&done) == NC_DONE && done.op == NC_LIST && done.ctx == 7 && !done.error);
    struct ninep_stat s;
    size_t k = ninep_stat_decode(done.data, done.length, &s);
    CHECK(k && s.name.n == 1 && s.name.s[0] == 'a');
    CHECK(ninep_stat_decode(done.data + k, done.length - k, &s) == done.length - k);

    CHECK(nc_open(&c, "d/f", 3, 8));
    CHECK(run(&done) == NC_DONE && done.op == NC_OPEN && !done.error && done.fid);
    uint32_t fid = done.fid;
    CHECK(nc_read(&c, fid, 1, 100000, 9));
    CHECK(run(&done) == NC_DONE && done.op == NC_READ && done.length == 4 &&
          !memcmp(done.data, "ello", 4));
    nc_clunk(&c, fid);
    CHECK(run(&done) == NC_DONE && done.op == NC_CLUNK && !nc_waiting(&c));
    CHECK(!nc_read(&c, fid, 0, 1, 1)); // the fid is gone

    // Paths that are not.
    CHECK(!nc_list(&c, "a//b", 4, 1) && !nc_list(&c, "/a", 2, 1) && !nc_list(&c, "a/", 2, 1));
    CHECK(!nc_list(&c, "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a", 33, 1));

    // Every job busy, and no more.
    for (unsigned i = 0; i < NC_JOBS; i++)
        CHECK(nc_open(&c, "f", 1, i));
    CHECK(!nc_open(&c, "f", 1, 99));
}

static void refusals(void)
{
    // A walk that stops short, and one refused: the job fails, not the session.
    struct nc_done done;
    connect();
    CHECK(nc_open(&c, "a/f", 3, 1));
    struct ninep_msg m = asked();
    CHECK(m.type == NINEP_TWALK && m.nwname == 2);
    CHECK(tell((struct ninep_msg){.type = NINEP_RWALK, .tag = m.tag, .nwqid = 1}) == NC_DONE);
    CHECK(nc_open(&c, "f", 1, 2));
    m = asked();
    size_t n = ninep_encode(
        &(struct ninep_msg){.type = NINEP_RERROR, .tag = m.tag, .ename = str("permission denied")},
        in, sizeof in);
    CHECK(nc_receive(&c, in, n, &done) == NC_DONE && done.error == NODE_ERROR_DENIED);

    // A listing of what is no directory is clunked first.
    CHECK(nc_list(&c, "f", 1, 3));
    CHECK(run(&done) == NC_DONE && done.error == NODE_ERROR_NOT_DIRECTORY);
    CHECK(nc_open(&c, "d", 1, 4));
    CHECK(run(&done) == NC_DONE && done.error == NODE_ERROR_IS_DIRECTORY);
    CHECK(nc_ready(&c) && !nc_waiting(&c));
}

static void broke(struct ninep_msg lie)
{
    CHECK(tell(lie) == NC_BROKEN);
    CHECK(!nc_ready(&c) && !nc_waiting(&c) && !nc_list(&c, "", 0, 1) && !nc_next(&c, out));
    struct nc_done done;
    CHECK(nc_receive(&c, in, 7, &done) == NC_BROKEN);
}

// Up to the request of type `want` of a listing of the root.
static struct ninep_msg until(uint8_t want)
{
    struct nc_done done;
    connect();
    CHECK(nc_list(&c, "", 0, 1));
    for (;;) {
        struct ninep_msg m = asked();
        if (m.type == want)
            return m;
        size_t n = ninep_encode(&m, in, sizeof in);
        uint8_t reply[NC_MSIZE];
        size_t k = answer(in, n, reply);
        CHECK(nc_receive(&c, reply, k, &done) == NC_MORE);
    }
}

static void lies(void)
{
    // The opening.
    struct ninep_msg v = {.type = NINEP_RVERSION,
                          .tag = NINEP_NOTAG,
                          .msize = NC_MSIZE,
                          .version = str(NINEP_VERSION)};
    struct ninep_msg lie;
    nc_init(&c);
    (void)asked();
    lie = v, lie.msize = NC_MSIZE + 1, broke(lie);
    nc_init(&c);
    (void)asked();
    lie = v, lie.msize = 8, broke(lie);
    nc_init(&c);
    (void)asked();
    lie = v, lie.version = str("unknown"), broke(lie);
    nc_init(&c);
    (void)asked();
    lie = v, lie.tag = 0, broke(lie);
    nc_init(&c);
    broke(v); // before it was asked
    nc_init(&c);
    (void)asked();
    CHECK(tell(v) == NC_MORE);
    struct ninep_msg a = asked();
    broke((struct ninep_msg){.type = NINEP_RATTACH, .tag = a.tag, .qid = qid(false, 1)});

    // A tag nothing waits on, a reply of another type, a request, a second
    // reply.
    struct ninep_msg m = until(NINEP_TOPEN);
    broke((struct ninep_msg){.type = NINEP_ROPEN, .tag = (uint16_t)(m.tag + 1)});
    m = until(NINEP_TOPEN);
    broke((struct ninep_msg){.type = NINEP_RCLUNK, .tag = m.tag});
    m = until(NINEP_TOPEN);
    broke((struct ninep_msg){.type = NINEP_TCLUNK, .tag = m.tag});
    m = until(NINEP_TOPEN);
    CHECK(tell((struct ninep_msg){.type = NINEP_ROPEN, .tag = m.tag, .qid = qid(true, 1)}) ==
          NC_MORE);
    broke((struct ninep_msg){.type = NINEP_ROPEN, .tag = m.tag, .qid = qid(true, 1)});

    // More qids than names.
    connect();
    CHECK(nc_open(&c, "f", 1, 1));
    m = asked();
    broke((struct ninep_msg){.type = NINEP_RWALK, .tag = m.tag, .nwqid = 2});

    // More bytes than asked for.
    static uint8_t big[NC_MSIZE];
    connect();
    CHECK(nc_open(&c, "f", 1, 1));
    struct nc_done done;
    CHECK(run(&done) == NC_DONE);
    CHECK(nc_read(&c, done.fid, 0, 3, 2));
    m = asked();
    broke((struct ninep_msg){.type = NINEP_RREAD, .tag = m.tag, .count = 4, .data = big});

    // A directory's bytes that are not whole entries, or hold a name that no
    // tree takes, or a mode that says other than the qid.
    static const char *const names[] = {"", ".", "..", "a/b"};
    uint8_t bytes[512];
    for (unsigned i = 0; i < 4; i++) {
        m = until(NINEP_TREAD);
        uint32_t k = (uint32_t)entry(bytes, sizeof bytes, names[i], false, 5);
        broke((struct ninep_msg){.type = NINEP_RREAD, .tag = m.tag, .count = k, .data = bytes});
    }
    uint32_t k = (uint32_t)entry(bytes, sizeof bytes, "ok", false, 5);
    m = until(NINEP_TREAD);
    broke((struct ninep_msg){.type = NINEP_RREAD, .tag = m.tag, .count = k - 1, .data = bytes});
    bytes[2 + 2 + 4] ^= NINEP_QTDIR; // the qid's type
    m = until(NINEP_TREAD);
    broke((struct ninep_msg){.type = NINEP_RREAD, .tag = m.tag, .count = k, .data = bytes});

    // A directory with no end is cut off, and the session goes on.
    m = until(NINEP_TREAD);
    uint32_t page = 0;
    while (page + k <= sizeof bytes)
        page += (uint32_t)entry(bytes + page, sizeof bytes - page, "ok", false, 5);
    unsigned reads = 0;
    while (m.type == NINEP_TREAD) {
        CHECK(reads++ <= NC_DIR_MAX / page);
        CHECK(tell((struct ninep_msg){
                  .type = NINEP_RREAD, .tag = m.tag, .count = page, .data = bytes}) == NC_MORE);
        m = asked();
    }
    CHECK(m.type == NINEP_TCLUNK);
    struct ninep_msg clunked = {.type = NINEP_RCLUNK, .tag = m.tag};
    size_t n = ninep_encode(&clunked, in, sizeof in);
    CHECK(nc_receive(&c, in, n, &done) == NC_DONE && done.error == NODE_ERROR_NO_SPACE &&
          nc_ready(&c));
}

static unsigned seed = 1;
static unsigned rnd(unsigned n)
{
    seed = seed * 1103515245u + 12345u;
    return (seed >> 16) % n;
}

// Every reply cut, grown or changed at random: the client may break, and must
// not read past what came or stop answering for itself. The sanitizers watch.
static void damage(void)
{
    static const char *const paths[] = {"", "d", "d/f", "f"};
    uint64_t fid = 0, broke_n = 0, done_n = 0;
    nc_init(&c);
    for (unsigned round = 0; round < 40000; round++) {
        if (!nc_ready(&c) && !nc_waiting(&c))
            nc_init(&c);
        if (nc_ready(&c)) {
            unsigned what = rnd(6);
            const char *path = paths[rnd(4)];
            if (what == 0)
                (void)nc_list(&c, path, strlen(path), round);
            else if (what == 1)
                (void)nc_open(&c, path, strlen(path), round);
            else if (what == 2 && fid)
                (void)nc_read(&c, (uint32_t)fid, rnd(8), rnd(9000), round);
            else if (what == 3 && fid)
                nc_clunk(&c, (uint32_t)fid), fid = 0;
        }
        size_t n = nc_next(&c, out);
        if (!n)
            continue;
        uint8_t reply[NC_MSIZE];
        size_t k = answer(out, n, reply);
        if (!rnd(4)) {
            switch (rnd(3)) {
            case 0:
                k = rnd((unsigned)k);
                break;
            case 1:
                k += rnd(16);
                break;
            default:
                for (unsigned i = rnd(3) + 1; i; i--)
                    reply[rnd((unsigned)k)] = (uint8_t)rnd(256);
            }
        }
        // Exactly as long as it claims, so that a read past it is seen.
        uint8_t *exact = malloc(k ? k : 1);
        memcpy(exact, reply, k);
        struct nc_done done;
        enum nc_result r = nc_receive(&c, exact, k, &done);
        if (r == NC_DONE) {
            done_n++;
            if (done.op == NC_OPEN && !done.error)
                fid = done.fid;
            for (size_t at = 0; done.op == NC_LIST && at < done.length;) {
                struct ninep_stat s;
                size_t e = ninep_stat_decode(done.data + at, done.length - at, &s);
                CHECK(e);
                at += e;
            }
        }
        broke_n += r == NC_BROKEN;
        free(exact);
    }
    CHECK(done_n > 100 && broke_n > 100);
}

// Each message unanswered is timed from when it went, and a walk the server's
// messages cannot hold ends the client, not only the job.
static void held_back(void)
{
    struct nc_done done;
    connect();
    CHECK(nc_since(&c, 5) == UINT64_MAX);
    CHECK(nc_list(&c, "", 0, 1));
    CHECK(nc_since(&c, 10) == UINT64_MAX); // not sent yet
    CHECK(asked().type == NINEP_TWALK);
    CHECK(nc_since(&c, 20) == 20);
    CHECK(nc_open(&c, "f", 1, 2));
    struct ninep_msg m = asked();
    CHECK(nc_since(&c, 30) == 20);
    size_t n = ninep_encode(
        &(struct ninep_msg){.type = NINEP_RERROR, .tag = m.tag, .ename = str("no")}, in, sizeof in);
    CHECK(nc_receive(&c, in, n, &done) == NC_DONE);
    CHECK(nc_since(&c, 40) == 20); // the first is still owed

    nc_init(&c);
    CHECK(asked().type == NINEP_TVERSION);
    CHECK(tell((struct ninep_msg){.type = NINEP_RVERSION,
                                  .tag = NINEP_NOTAG,
                                  .msize = NINEP_MSIZE_MIN,
                                  .version = str(NINEP_VERSION)}) == NC_MORE);
    m = asked();
    CHECK(tell((struct ninep_msg){.type = NINEP_RATTACH, .tag = m.tag, .qid = qid(true, 1)}) ==
          NC_ATTACHED);
    static char path[NC_PATH];
    memset(path, 'a', sizeof path);
    for (unsigned i = 100; i < 400; i += 100)
        path[i] = '/';
    CHECK(nc_list(&c, path, 400, 3) && !nc_broken(&c));
    CHECK(!nc_next(&c, out) && nc_broken(&c));
}

int main(void)
{
    held_back();
    honest();
    refusals();
    lies();
    damage();
    return 0;
}
