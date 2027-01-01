// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <nineexport/nineexport.h>

// The Plan 9 spellings, one table (services §3.3).
#define NO_FILE "file does not exist"
#define DENIED "permission denied"
#define NOT_DIR "not a directory"
#define READ_ONLY "read only file system"
#define BAD_FID "unknown fid"
#define FID_USED "duplicate fid"
#define IO "i/o error"
#define NO_ROOM "no space left on device"
#define BAD_NAME "bad file name"
#define BAD_ARG "bad argument"

static const char *error_text(int32_t e)
{
    switch (e) {
    case NODE_ERROR_NOT_FOUND:
        return NO_FILE;
    case NODE_ERROR_NOT_DIRECTORY:
        return NOT_DIR;
    case NODE_ERROR_IS_DIRECTORY:
        return "file is a directory";
    case NODE_ERROR_DENIED:
        return DENIED;
    case NODE_ERROR_BAD_NAME:
        return BAD_NAME;
    case NODE_ERROR_INVALID:
        return BAD_ARG;
    case NODE_ERROR_NO_SPACE:
        return NO_ROOM;
    case NODE_ERROR_STALE:
        return "stale file handle";
    case NODE_ERROR_DISCONNECTED:
        return "connection is closed";
    default:
        return IO;
    }
}

static struct ninep_str text(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

static enum nx_step send(struct nx *x, struct ninep_msg *m, uint8_t *out, size_t *length)
{
    m->tag = x->tag;
    x->calling = false;
    uint32_t most = x->msize ? x->msize : NINEP_MSIZE_MIN;
    *length = ninep_encode(m, out, most);
    if (!*length) { // a stat of a long name, under a small msize
        struct ninep_msg e = {.type = NINEP_RERROR, .tag = m->tag, .ename = text(BAD_ARG)};
        *length = ninep_encode(&e, out, most);
    }
    return *length ? NX_REPLY : NX_CLOSE;
}

static enum nx_step refuse(struct nx *x, const char *why, uint8_t *out, size_t *length)
{
    struct ninep_msg m = {.type = NINEP_RERROR, .ename = text(why)};
    return send(x, &m, out, length);
}

// The reply that carries nothing but its type.
static enum nx_step done(struct nx *x, uint8_t *out, size_t *length)
{
    struct ninep_msg m = {.type = (uint8_t)(x->type + 1)};
    return send(x, &m, out, length);
}

static struct nx_fid *find(struct nx *x, uint32_t fid)
{
    for (unsigned i = 0; i < NX_FIDS; i++) {
        if (x->fid[i].used && x->fid[i].fid == fid)
            return &x->fid[i];
    }
    return nullptr;
}

static void unbind(struct nx *x, struct nx_fid *f)
{
    x->config.node_drop(x->config.ctx, f->node);
    *f = (struct nx_fid){};
}

// A walk in flight holds nodes that no fid has yet.
static void abandon(struct nx *x)
{
    if (x->calling && x->type == NINEP_TWALK) {
        if (x->walk.to)
            x->config.node_drop(x->config.ctx, x->walk.to);
        if (x->walk.node)
            x->config.node_drop(x->config.ctx, x->walk.node);
        x->walk.to = x->walk.node = 0;
    }
    if (x->calling && x->type == NINEP_TATTACH)
        x->config.node_drop(x->config.ctx, x->fid[x->slot].node);
    x->calling = false;
}

void nx_reset(struct nx *x)
{
    abandon(x);
    for (unsigned i = 0; i < NX_FIDS; i++) {
        if (x->fid[i].used)
            unbind(x, &x->fid[i]);
    }
}

void nx_init(struct nx *x, const struct nx_config *config, uint32_t root, struct ninep_qid qid)
{
    *x = (struct nx){.config = *config, .root = root, .root_qid = qid};
}

// ---- walking ----

// The names of a path, into the request.
static bool split(const char *path, size_t n, struct nx_request *r)
{
    r->nnames = 0;
    for (size_t from = 0, i = 0; i <= n; i++) {
        if (i < n && path[i] != '/')
            continue;
        if (i > from) {
            if (r->nnames == NX_DEPTH)
                return false;
            r->names[r->nnames++] = (struct ninep_str){path + from, (uint16_t)(i - from)};
        }
        from = i + 1;
    }
    return true;
}

static unsigned depth(const char *path, size_t n)
{
    unsigned d = n != 0;
    for (size_t i = 0; i < n; i++)
        d += path[i] == '/';
    return d;
}

static enum nx_step walk_end(struct nx *x, const char *why, uint8_t *out, size_t *length)
{
    struct nx_fid *f = &x->fid[x->slot];
    if (x->walk.to)
        x->config.node_drop(x->config.ctx, x->walk.to);
    x->walk.to = 0;
    if (why || x->walk.done < x->walk.nwname) {
        if (x->walk.node)
            x->config.node_drop(x->config.ctx, x->walk.node);
        x->walk.node = 0;
        if (why && !x->walk.done)
            return refuse(x, why, out, length);
    } else {
        // Every name: newfid is the node reached.
        struct nx_fid *n = x->walk.newfid == f->fid ? f : nullptr;
        for (unsigned i = 0; i < NX_FIDS && !n; i++) {
            if (!x->fid[i].used)
                n = &x->fid[i];
        }
        if (!n) {
            x->config.node_drop(x->config.ctx, x->walk.node);
            x->walk.node = 0;
            return refuse(x, NO_ROOM, out, length);
        }
        struct ninep_qid qid = x->walk.done ? x->walk.qid[x->walk.done - 1] : f->qid;
        if (n->used)
            x->config.node_drop(x->config.ctx, n->node);
        *n = (struct nx_fid){.used = true,
                             .fid = x->walk.newfid,
                             .node = x->walk.node,
                             .qid = qid,
                             .length = x->walk.length};
        memcpy(n->path, x->walk.path, x->walk.length);
        x->walk.node = 0;
    }
    struct ninep_msg m = {.type = NINEP_RWALK, .nwqid = x->walk.done};
    memcpy(m.wqid, x->walk.qid, x->walk.done * sizeof *m.wqid);
    return send(x, &m, out, length);
}

// Asks for the next name, or for a copy when there are none.
static enum nx_step walk_next(struct nx *x, uint8_t *out, size_t *length, struct nx_request *r)
{
    struct nx_fid *f = &x->fid[x->slot];
    uint32_t from = x->walk.node ? x->walk.node : f->node;
    memcpy(x->walk.next, x->walk.path, x->walk.length);
    size_t n = x->walk.length;
    *r = (struct nx_request){.call = NX_WALK};
    if (x->walk.nwname) {
        struct ninep_str name = x->walk.name[x->walk.done];
        struct ninep_qid at = x->walk.done ? x->walk.qid[x->walk.done - 1] : f->qid;
        if (!(at.type & NINEP_QTDIR))
            return walk_end(x, NOT_DIR, out, length);
        if (name.n == 2 && !memcmp(name.s, "..", 2)) {
            while (n && x->walk.next[n - 1] != '/')
                n--;
            n -= n != 0;
            from = x->root;
            if (!split(x->walk.next, n, r))
                return walk_end(x, BAD_NAME, out, length);
        } else {
            bool bad = !name.n || name.n > 255 || (name.n == 1 && name.s[0] == '.');
            for (unsigned i = 0; i < name.n; i++)
                bad |= name.s[i] == '/';
            if (bad || depth(x->walk.next, n) == NX_DEPTH || n + 1 + name.n > NX_PATH)
                return walk_end(x, BAD_NAME, out, length);
            if (n)
                x->walk.next[n++] = '/';
            memcpy(x->walk.next + n, name.s, name.n);
            n += name.n;
            r->nnames = 1;
            r->names[0] = name;
        }
    }
    x->walk.next_length = (uint16_t)n;
    x->walk.to = x->config.node_new(x->config.ctx);
    if (!x->walk.to)
        return walk_end(x, NO_ROOM, out, length);
    r->node = from;
    r->to = x->walk.to;
    x->calling = true;
    return NX_CALL;
}

static enum nx_step walked(struct nx *x, const struct nx_answer *a, uint8_t *out, size_t *length,
                           struct nx_request *r)
{
    if (a->error)
        return walk_end(x, error_text(a->error), out, length);
    if (x->walk.node)
        x->config.node_drop(x->config.ctx, x->walk.node);
    x->walk.node = x->walk.to;
    x->walk.to = 0;
    x->walk.length = x->walk.next_length;
    memcpy(x->walk.path, x->walk.next, x->walk.length);
    if (x->walk.nwname) {
        x->walk.qid[x->walk.done] = x->walk.length ? a->qid : x->root_qid;
        x->walk.done++;
    }
    if (x->walk.done == x->walk.nwname)
        return walk_end(x, nullptr, out, length);
    return walk_next(x, out, length, r);
}

static enum nx_step walk(struct nx *x, struct nx_fid *f, const struct ninep_msg *m, uint8_t *out,
                         size_t *length, struct nx_request *r)
{
    if (f->open)
        return refuse(x, BAD_ARG, out, length);
    if (m->newfid != m->fid && (m->newfid == NINEP_NOFID || find(x, m->newfid)))
        return refuse(x, FID_USED, out, length);
    memset(&x->walk, 0, sizeof x->walk);
    x->slot = (uint32_t)(f - x->fid);
    x->walk.newfid = m->newfid;
    x->walk.nwname = m->nwname;
    x->walk.length = f->length;
    memcpy(x->walk.path, f->path, f->length);
    // The message goes: the names are kept.
    size_t used = 0;
    for (unsigned i = 0; i < m->nwname; i++) {
        struct ninep_str name = m->wname[i];
        if (name.n > sizeof x->walk.names - used)
            return refuse(x, BAD_NAME, out, length);
        memcpy(x->walk.names + used, name.s, name.n);
        x->walk.name[i] = (struct ninep_str){x->walk.names + used, name.n};
        used += name.n;
    }
    return walk_next(x, out, length, r);
}

// ---- the messages ----

static enum nx_step call(struct nx *x, struct nx_fid *f, struct nx_request *r, enum nx_call what)
{
    x->slot = (uint32_t)(f - x->fid);
    x->calling = true;
    r->call = what;
    r->node = f->node;
    return NX_CALL;
}

static enum nx_step version(struct nx *x, const struct ninep_msg *m, uint8_t *out, size_t *length)
{
    nx_reset(x);
    x->msize = 0;
    if (m->msize < NINEP_MSIZE_MIN)
        return refuse(x, BAD_ARG, out, length);
    x->msize = m->msize < NX_MSIZE ? m->msize : NX_MSIZE;
    // "9P2000.vx" and the like are answered with the plain one: no extension.
    bool ours = m->version.n >= 6 && !memcmp(m->version.s, NINEP_VERSION, 6) &&
                (m->version.n == 6 || m->version.s[6] == '.');
    struct ninep_msg reply = {.type = NINEP_RVERSION,
                              .msize = x->msize,
                              .version = text(ours ? NINEP_VERSION : "unknown")};
    enum nx_step step = send(x, &reply, out, length);
    if (!ours)
        x->msize = 0;
    return step;
}

static enum nx_step attach(struct nx *x, const struct ninep_msg *m, uint8_t *out, size_t *length,
                           struct nx_request *r)
{
    if (m->afid != NINEP_NOFID || m->aname.n)
        return refuse(x, DENIED, out, length);
    if (m->fid == NINEP_NOFID || find(x, m->fid))
        return refuse(x, FID_USED, out, length);
    struct nx_fid *f = nullptr;
    for (unsigned i = 0; i < NX_FIDS && !f; i++) {
        if (!x->fid[i].used)
            f = &x->fid[i];
    }
    if (!f)
        return refuse(x, NO_ROOM, out, length);
    *r = (struct nx_request){};
    uint32_t node = x->config.node_new(x->config.ctx);
    if (!node)
        return refuse(x, NO_ROOM, out, length);
    // A copy of the root's node; the fid is there once it is.
    *f = (struct nx_fid){.fid = m->fid, .node = node, .qid = x->root_qid};
    x->slot = (uint32_t)(f - x->fid);
    x->calling = true;
    *r = (struct nx_request){.call = NX_WALK, .node = x->root, .to = node};
    return NX_CALL;
}

enum nx_step nx_message(struct nx *x, const uint8_t *message, size_t n, uint8_t *out,
                        size_t *length, struct nx_request *r)
{
    struct ninep_msg m;
    enum ninep_result read = ninep_decode(message, n, &m);
    if (x->calling || read == NINEP_BAD || (x->msize && n > x->msize))
        return NX_CLOSE;
    x->type = m.type;
    x->tag = m.tag;
    if (read == NINEP_UNKNOWN)
        return refuse(x, "unknown message", out, length);
    if (m.type == NINEP_TVERSION)
        return version(x, &m, out, length);
    if (!x->msize || m.type & 1) // an R message is not a client's to send
        return NX_CLOSE;
    switch (m.type) {
    case NINEP_TAUTH:
        return refuse(x, "authentication not required", out, length);
    case NINEP_TATTACH:
        return attach(x, &m, out, length, r);
    case NINEP_TFLUSH:
        return done(x, out, length);
    default:
        break;
    }
    struct nx_fid *f = find(x, m.fid);
    if (!f)
        return refuse(x, BAD_FID, out, length);
    *r = (struct nx_request){};
    switch (m.type) {
    case NINEP_TWALK:
        return walk(x, f, &m, out, length, r);
    case NINEP_TOPEN: {
        if (f->open)
            return refuse(x, BAD_ARG, out, length);
        if (m.mode != NINEP_OREAD)
            return refuse(x, READ_ONLY, out, length);
        f->open = true;
        struct ninep_msg reply = {
            .type = NINEP_ROPEN, .qid = f->qid, .iounit = x->msize - NINEP_IOHDR};
        return send(x, &reply, out, length);
    }
    case NINEP_TREAD: {
        if (!f->open)
            return refuse(x, BAD_ARG, out, length);
        uint32_t most = x->msize - NINEP_IOHDR;
        x->count = m.count < most ? m.count : most;
        bool dir = f->qid.type & NINEP_QTDIR;
        if (dir) {
            if (!m.offset)
                f->offset = f->cursor = 0;
            else if (m.offset != f->offset)
                return refuse(x, BAD_ARG, out, length);
        }
        if (!x->count) {
            struct ninep_msg reply = {.type = NINEP_RREAD, .data = out};
            return send(x, &reply, out, length);
        }
        r->offset = m.offset;
        r->cursor = f->cursor;
        r->count = dir ? NX_ENTRIES : x->count;
        return call(x, f, r, dir ? NX_READDIR : NX_READ);
    }
    case NINEP_TSTAT:
        return call(x, f, r, NX_STAT);
    case NINEP_TCLUNK:
        unbind(x, f);
        return done(x, out, length);
    case NINEP_TREMOVE:
        unbind(x, f); // the fid goes whether or not the file does
        return refuse(x, READ_ONLY, out, length);
    default: // Twrite, Tcreate, Twstat
        return refuse(x, READ_ONLY, out, length);
    }
}

// ---- the answers ----

static struct ninep_stat stat_of(const struct nx_entry *e, struct ninep_str name)
{
    bool dir = e->qid.type & NINEP_QTDIR;
    return (struct ninep_stat){.qid = e->qid,
                               .mode = dir ? NINEP_DMDIR | 0775u : 0664u,
                               .atime = e->mtime,
                               .mtime = e->mtime,
                               .length = dir ? 0 : e->length,
                               .name = name,
                               .uid = text("none"),
                               .gid = text("none"),
                               .muid = text("none")};
}

static enum nx_step listed(struct nx *x, struct nx_fid *f, const struct nx_answer *a, uint8_t *out,
                           size_t *length)
{
    uint8_t *data = out + NINEP_RREAD_DATA;
    uint32_t used = 0, i = 0;
    for (; i < a->count && i < NX_ENTRIES; i++) {
        struct ninep_stat s = stat_of(&a->entries[i], a->entries[i].name);
        size_t n = ninep_stat_encode(&s, data + used, x->count - used);
        if (!n)
            break;
        used += (uint32_t)n;
        f->cursor = a->entries[i].qid.path;
    }
    if (a->count && !used)
        return refuse(x, BAD_ARG, out, length); // not one entry fits
    f->offset += used;
    struct ninep_msg reply = {.type = NINEP_RREAD, .count = used, .data = data};
    return send(x, &reply, out, length);
}

enum nx_step nx_answer(struct nx *x, const struct nx_answer *a, uint8_t *out, size_t *length,
                       struct nx_request *r)
{
    if (!x->calling)
        return NX_CLOSE;
    struct nx_fid *f = &x->fid[x->slot];
    switch (x->type) {
    case NINEP_TWALK:
        return walked(x, a, out, length, r);
    case NINEP_TATTACH: {
        if (a->error) {
            unbind(x, f);
            return refuse(x, error_text(a->error), out, length);
        }
        f->used = true;
        struct ninep_msg reply = {.type = NINEP_RATTACH, .qid = f->qid};
        return send(x, &reply, out, length);
    }
    case NINEP_TSTAT: {
        if (a->error)
            return refuse(x, error_text(a->error), out, length);
        // The name is the fid's own last, whatever the tree calls the node.
        size_t from = f->length;
        while (from && f->path[from - 1] != '/')
            from--;
        struct ninep_str name =
            f->length ? (struct ninep_str){f->path + from, (uint16_t)(f->length - from)}
                      : text("/");
        struct ninep_msg reply = {.type = NINEP_RSTAT, .stat = stat_of(&a->entry, name)};
        return send(x, &reply, out, length);
    }
    case NINEP_TREAD: {
        if (f->qid.type & NINEP_QTDIR) {
            if (a->error)
                return refuse(x, error_text(a->error), out, length);
            return listed(x, f, a, out, length);
        }
        // A stream with nothing now: the read does not wait.
        if (a->error && a->error != NODE_ERROR_WOULD_BLOCK)
            return refuse(x, error_text(a->error), out, length);
        size_t n = a->error ? 0 : a->length < x->count ? a->length : x->count;
        struct ninep_msg reply = {.type = NINEP_RREAD, .count = (uint32_t)n, .data = a->data};
        if (!n)
            reply.data = out;
        return send(x, &reply, out, length);
    }
    default:
        return NX_CLOSE;
    }
}
