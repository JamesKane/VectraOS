// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <nineclient/nineclient.h>

enum { VERSIONING, ATTACHING, READY, BROKEN };
enum { FREE, WALK, OPEN, READ, CLUNK };

#define VERSION_TAG NINEP_NOTAG
#define ATTACH_TAG (NC_JOBS + 1) // a job's is its index

static bool test(const uint64_t *set, uint32_t i)
{
    return set[i / 64] >> i % 64 & 1;
}
static void put_bit(uint64_t *set, uint32_t i, bool on)
{
    if (on)
        set[i / 64] |= UINT64_C(1) << i % 64;
    else
        set[i / 64] &= ~(UINT64_C(1) << i % 64);
}

void nc_init(struct nc *c)
{
    c->state = VERSIONING;
    c->sent = false;
    c->msize = NC_MSIZE;
    c->root = (struct ninep_qid){};
    memset(c->fids, 0, sizeof c->fids);
    memset(c->clunks, 0, sizeof c->clunks);
    for (unsigned i = 0; i < NC_JOBS; i++)
        c->job[i].state = FREE;
    put_bit(c->fids, 0, true);
}

bool nc_ready(const struct nc *c)
{
    return c->state == READY;
}

bool nc_waiting(const struct nc *c)
{
    if (c->state == VERSIONING || c->state == ATTACHING)
        return true;
    for (unsigned i = 0; c->state == READY && i < NC_JOBS; i++) {
        if (c->job[i].state)
            return true;
    }
    return false;
}

bool nc_broken(const struct nc *c)
{
    return c->state == BROKEN;
}

uint64_t nc_since(struct nc *c, uint64_t now)
{
    uint64_t oldest = UINT64_MAX;
    if (c->state == VERSIONING || c->state == ATTACHING) {
        if (c->sent) {
            c->since = c->since ? c->since : now;
            oldest = c->since;
        }
        return oldest;
    }
    for (unsigned i = 0; c->state == READY && i < NC_JOBS; i++) {
        struct nc_job *j = &c->job[i];
        if (!j->state || !j->sent)
            continue;
        j->since = j->since ? j->since : now;
        oldest = j->since < oldest ? j->since : oldest;
    }
    return oldest;
}

static struct nc_job *free_job(struct nc *c)
{
    for (unsigned i = 0; c->state == READY && i < NC_JOBS; i++) {
        if (!c->job[i].state)
            return &c->job[i];
    }
    return nullptr;
}

static uint32_t free_fid(const struct nc *c)
{
    for (uint32_t i = 1; i < NC_FIDS; i++) {
        if (!test(c->fids, i))
            return i;
    }
    return 0;
}

// The names of a path, into out. False: too many, or one that is empty.
static bool names_of(const char *path, size_t n, struct ninep_str out[NINEP_WALK_MAX],
                     uint16_t *count)
{
    *count = 0;
    for (size_t from = 0, i = 0; n && i <= n; i++) {
        if (i < n && path[i] != '/')
            continue;
        if (i == from || i - from > NODE_MAX_NAME || *count == NINEP_WALK_MAX)
            return false;
        out[(*count)++] = (struct ninep_str){path + from, (uint16_t)(i - from)};
        from = i + 1;
    }
    return true;
}

static bool walk_job(struct nc *c, enum nc_op op, const char *path, size_t n, uint64_t ctx)
{
    struct nc_job *j = free_job(c);
    uint32_t fid = free_fid(c);
    struct ninep_str names[NINEP_WALK_MAX];
    uint16_t count;
    if (!j || !fid || n > NC_PATH || !names_of(path, n, names, &count))
        return false;
    put_bit(c->fids, fid, true);
    j->state = WALK;
    j->sent = false;
    j->op = op;
    j->fid = fid;
    j->ctx = ctx;
    j->error = 0;
    j->offset = 0;
    j->length = 0;
    j->qid = c->root;
    j->names = count;
    j->path_length = (uint16_t)n;
    if (n)
        memcpy(j->path, path, n);
    return true;
}

bool nc_list(struct nc *c, const char *path, size_t n, uint64_t ctx)
{
    return walk_job(c, NC_LIST, path, n, ctx);
}

bool nc_open(struct nc *c, const char *path, size_t n, uint64_t ctx)
{
    return walk_job(c, NC_OPEN, path, n, ctx);
}

bool nc_read(struct nc *c, uint32_t fid, uint64_t offset, uint32_t count, uint64_t ctx)
{
    struct nc_job *j = free_job(c);
    if (!j || !fid || fid >= NC_FIDS || !test(c->fids, fid))
        return false;
    j->state = READ;
    j->sent = false;
    j->op = NC_READ;
    j->fid = fid;
    j->ctx = ctx;
    j->error = 0;
    j->offset = offset;
    j->count = count < c->msize - NINEP_IOHDR ? count : c->msize - NINEP_IOHDR;
    return true;
}

static void clunk_start(struct nc_job *j, uint32_t fid)
{
    j->state = CLUNK;
    j->sent = false;
    j->fid = fid;
}

void nc_clunk(struct nc *c, uint32_t fid)
{
    if (c->state == READY && fid && fid < NC_FIDS && test(c->fids, fid))
        put_bit(c->clunks, fid, true);
}

size_t nc_next(struct nc *c, uint8_t *out)
{
    struct ninep_msg m = {};
    if (c->state == VERSIONING || c->state == ATTACHING) {
        if (c->sent)
            return 0;
        c->sent = true;
        c->since = 0;
        if (c->state == VERSIONING)
            m = (struct ninep_msg){.type = NINEP_TVERSION,
                                   .tag = VERSION_TAG,
                                   .msize = NC_MSIZE,
                                   .version = {NINEP_VERSION, sizeof NINEP_VERSION - 1}};
        else
            m = (struct ninep_msg){.type = NINEP_TATTACH,
                                   .tag = ATTACH_TAG,
                                   .fid = 0,
                                   .afid = NINEP_NOFID,
                                   .uname = {"none", 4},
                                   .aname = {"", 0}};
        return ninep_encode(&m, out, NC_MSIZE);
    }
    if (c->state != READY)
        return 0;
    // A clunk that waited for a job.
    for (uint32_t fid = 1; fid < NC_FIDS; fid++) {
        if (!test(c->clunks, fid))
            continue;
        struct nc_job *j = free_job(c);
        if (!j)
            break;
        put_bit(c->clunks, fid, false);
        j->op = NC_CLUNK;
        j->ctx = 0;
        j->error = 0;
        clunk_start(j, fid);
    }
    for (unsigned i = 0; i < NC_JOBS; i++) {
        struct nc_job *j = &c->job[i];
        if (!j->state || j->sent)
            continue;
        m = (struct ninep_msg){.tag = (uint16_t)i, .fid = j->fid};
        switch (j->state) {
        case WALK:
            m.type = NINEP_TWALK;
            m.fid = 0;
            m.newfid = j->fid;
            (void)names_of(j->path, j->path_length, m.wname, &m.nwname); // judged when begun
            break;
        case OPEN:
            m.type = NINEP_TOPEN;
            m.mode = NINEP_OREAD;
            break;
        case READ:
            m.type = NINEP_TREAD;
            m.offset = j->offset;
            m.count = j->count;
            break;
        default:
            m.type = NINEP_TCLUNK;
        }
        j->sent = true;
        j->since = 0;
        size_t n = ninep_encode(&m, out, c->msize);
        if (n)
            return n;
        c->state = BROKEN; // a walk no msize of the server's holds
        return 0;
    }
    return 0;
}

static enum nc_result broken(struct nc *c)
{
    c->state = BROKEN;
    return NC_BROKEN;
}

// The Plan 9 spellings that mean something to a caller.
static int32_t error_of(struct ninep_str s)
{
    static const struct {
        const char *text;
        int32_t error;
    } known[] = {
        {"file does not exist", NODE_ERROR_NOT_FOUND},
        {"permission denied", NODE_ERROR_DENIED},
        {"not a directory", NODE_ERROR_NOT_DIRECTORY},
        {"file is a directory", NODE_ERROR_IS_DIRECTORY},
    };
    for (unsigned i = 0; i < sizeof known / sizeof *known; i++) {
        if (s.n == strlen(known[i].text) && !memcmp(s.s, known[i].text, s.n))
            return known[i].error;
    }
    return NODE_ERROR_IO;
}

// A directory's bytes: whole entries, each of a name a tree can hold.
static bool entries_ok(const uint8_t *data, size_t n)
{
    for (size_t at = 0; at < n;) {
        struct ninep_stat s;
        size_t k = ninep_stat_decode(data + at, n - at, &s);
        if (!k)
            return false;
        const char *name = s.name.s;
        if (!s.name.n || s.name.n > NODE_MAX_NAME || (s.name.n == 1 && name[0] == '.') ||
            (s.name.n == 2 && name[0] == '.' && name[1] == '.') ||
            !(s.mode & NINEP_DMDIR) != !(s.qid.type & NINEP_QTDIR))
            return false;
        for (unsigned i = 0; i < s.name.n; i++) {
            if (name[i] == '/')
                return false;
        }
        at += k;
    }
    return true;
}

static enum nc_result finish(struct nc *c, struct nc_job *j, struct nc_done *done, int32_t error)
{
    (void)c;
    *done = (struct nc_done){.op = j->op, .ctx = j->ctx, .error = error};
    if (!error && j->op == NC_LIST) {
        done->data = j->dir;
        done->length = j->length;
    }
    if (!error && j->op == NC_OPEN) {
        done->fid = j->fid;
        done->qid = j->qid;
    }
    j->state = FREE;
    return NC_DONE;
}

// The job failed with a fid bound: it is let go before the job ends.
static enum nc_result failed(struct nc_job *j, int32_t error)
{
    j->error = error;
    clunk_start(j, j->fid);
    return NC_MORE;
}

static enum nc_result connecting(struct nc *c, const struct ninep_msg *m)
{
    if (!c->sent)
        return broken(c);
    if (c->state == VERSIONING) {
        if (m->type != NINEP_RVERSION || m->tag != VERSION_TAG || m->msize < NINEP_MSIZE_MIN ||
            m->msize > NC_MSIZE || m->version.n != sizeof NINEP_VERSION - 1 ||
            memcmp(m->version.s, NINEP_VERSION, sizeof NINEP_VERSION - 1))
            return broken(c);
        c->msize = m->msize;
        c->state = ATTACHING;
        c->sent = false;
        return NC_MORE;
    }
    if (m->type != NINEP_RATTACH || m->tag != ATTACH_TAG || !(m->qid.type & NINEP_QTDIR))
        return broken(c);
    c->root = m->qid;
    c->state = READY;
    return NC_ATTACHED;
}

enum nc_result nc_receive(struct nc *c, const uint8_t *message, size_t n, struct nc_done *done)
{
    *done = (struct nc_done){};
    struct ninep_msg m;
    if (c->state == BROKEN || n > c->msize || ninep_decode(message, n, &m) != NINEP_OK)
        return broken(c);
    if (c->state != READY)
        return connecting(c, &m);
    if (m.tag >= NC_JOBS || !c->job[m.tag].state || !c->job[m.tag].sent)
        return broken(c);
    struct nc_job *j = &c->job[m.tag];
    static const uint8_t asked[] = {
        [WALK] = NINEP_RWALK, [OPEN] = NINEP_ROPEN, [READ] = NINEP_RREAD, [CLUNK] = NINEP_RCLUNK};
    bool error = m.type == NINEP_RERROR;
    if (!error && m.type != asked[j->state])
        return broken(c);
    switch (j->state) {
    case WALK:
        if (!error && m.nwqid > j->names)
            return broken(c);
        if (error || m.nwqid < j->names) {
            put_bit(c->fids, j->fid, false); // no fid was made
            return finish(c, j, done, error ? error_of(m.ename) : NODE_ERROR_NOT_FOUND);
        }
        if (j->names)
            j->qid = m.wqid[j->names - 1];
        if (j->op == NC_LIST && !(j->qid.type & NINEP_QTDIR))
            return failed(j, NODE_ERROR_NOT_DIRECTORY);
        if (j->op == NC_OPEN && j->qid.type & NINEP_QTDIR)
            return failed(j, NODE_ERROR_IS_DIRECTORY);
        j->state = OPEN;
        j->sent = false;
        return NC_MORE;
    case OPEN:
        if (error)
            return failed(j, error_of(m.ename));
        if ((m.qid.type & NINEP_QTDIR) != (j->qid.type & NINEP_QTDIR))
            return failed(j, NODE_ERROR_IO);
        if (j->op == NC_OPEN)
            return finish(c, j, done, 0);
        j->state = READ;
        j->sent = false;
        j->count = c->msize - NINEP_IOHDR;
        return NC_MORE;
    case READ:
        if (error) {
            if (j->op == NC_LIST)
                return failed(j, error_of(m.ename));
            return finish(c, j, done, error_of(m.ename));
        }
        if (m.count > j->count)
            return broken(c);
        if (j->op == NC_READ) {
            finish(c, j, done, 0);
            done->data = m.data;
            done->length = m.count;
            return NC_DONE;
        }
        if (!m.count) {
            clunk_start(j, j->fid);
            return NC_MORE;
        }
        if (!entries_ok(m.data, m.count))
            return broken(c);
        if (m.count > NC_DIR_MAX - j->length)
            return failed(j, NODE_ERROR_NO_SPACE);
        memcpy(j->dir + j->length, m.data, m.count);
        j->length += m.count;
        j->offset += m.count;
        j->sent = false;
        return NC_MORE;
    default: // CLUNK: an Rerror takes the fid too
        put_bit(c->fids, j->fid, false);
        return finish(c, j, done, j->error);
    }
}
