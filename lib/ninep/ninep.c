// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <ninep/ninep.h>

// ---- reading ----

struct reader {
    const uint8_t *at;
    size_t left;
    bool bad;
};

static const uint8_t *take(struct reader *r, size_t n)
{
    if (r->bad || n > r->left) {
        r->bad = true;
        return nullptr;
    }
    const uint8_t *p = r->at;
    r->at += n;
    r->left -= n;
    return p;
}

static uint64_t get(struct reader *r, unsigned bytes)
{
    const uint8_t *p = take(r, bytes);
    uint64_t v = 0;
    for (unsigned i = 0; p && i < bytes; i++)
        v |= (uint64_t)p[i] << (8 * i);
    return v;
}

static uint8_t get1(struct reader *r)
{
    return (uint8_t)get(r, 1);
}
static uint16_t get2(struct reader *r)
{
    return (uint16_t)get(r, 2);
}
static uint32_t get4(struct reader *r)
{
    return (uint32_t)get(r, 4);
}

// UTF-8 of scalar values, no overlong forms, and no NUL.
static bool utf8(const uint8_t *s, size_t n)
{
    for (size_t i = 0; i < n;) {
        uint32_t c = s[i];
        unsigned more = c < 0x80 ? 0 : c >> 5 == 6 ? 1 : c >> 4 == 14 ? 2 : c >> 3 == 30 ? 3 : 4;
        if (!c || more == 4 || more >= n - i)
            return false;
        if (more)
            c &= 0x3fu >> more;
        for (unsigned k = 1; k <= more; k++) {
            if ((s[i + k] & 0xc0) != 0x80)
                return false;
            c = c << 6 | (s[i + k] & 0x3f);
        }
        static const uint32_t least[] = {0, 0x80, 0x800, 0x10000};
        if (c < least[more] || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff))
            return false;
        i += more + 1;
    }
    return true;
}

static struct ninep_str get_string(struct reader *r)
{
    uint16_t n = get2(r);
    const uint8_t *p = take(r, n);
    if (p && !utf8(p, n))
        r->bad = true;
    return r->bad ? (struct ninep_str){} : (struct ninep_str){(const char *)p, n};
}

static struct ninep_qid get_qid(struct reader *r)
{
    struct ninep_qid q;
    q.type = get1(r);
    q.version = get4(r);
    q.path = get(r, 8);
    return q;
}

size_t ninep_stat_decode(const uint8_t *data, size_t n, struct ninep_stat *s)
{
    struct reader whole = {data, n, false};
    uint16_t size = get2(&whole);
    const uint8_t *body = take(&whole, size);
    if (!body)
        return 0;
    struct reader r = {body, size, false};
    s->type = get2(&r);
    s->dev = get4(&r);
    s->qid = get_qid(&r);
    s->mode = get4(&r);
    s->atime = get4(&r);
    s->mtime = get4(&r);
    s->length = get(&r, 8);
    s->name = get_string(&r);
    s->uid = get_string(&r);
    s->gid = get_string(&r);
    s->muid = get_string(&r);
    return r.bad || r.left ? 0 : (size_t)size + 2;
}

int64_t ninep_frame(const uint8_t *data, size_t have, uint32_t msize)
{
    if (have < 4)
        return 0;
    struct reader r = {data, have, false};
    uint32_t size = get4(&r);
    if (size < NINEP_HEADER || size > msize)
        return -1;
    return size <= have ? size : 0;
}

// Rstat and Twstat: n[2] and that many bytes, which are one entry.
static void get_counted_stat(struct reader *r, struct ninep_stat *s)
{
    uint16_t n = get2(r);
    const uint8_t *p = take(r, n);
    if (p && (!n || ninep_stat_decode(p, n, s) != n))
        r->bad = true;
}

enum ninep_result ninep_decode(const uint8_t *data, size_t n, struct ninep_msg *m)
{
    *m = (struct ninep_msg){};
    struct reader r = {data, n, false};
    uint32_t size = get4(&r);
    m->type = get1(&r);
    m->tag = get2(&r);
    if (r.bad || size != n)
        return NINEP_BAD;
    switch (m->type) {
    case NINEP_TVERSION:
    case NINEP_RVERSION:
        m->msize = get4(&r);
        m->version = get_string(&r);
        break;
    case NINEP_TAUTH:
        m->afid = get4(&r);
        m->uname = get_string(&r);
        m->aname = get_string(&r);
        break;
    case NINEP_TATTACH:
        m->fid = get4(&r);
        m->afid = get4(&r);
        m->uname = get_string(&r);
        m->aname = get_string(&r);
        break;
    case NINEP_RAUTH:
    case NINEP_RATTACH:
        m->qid = get_qid(&r);
        break;
    case NINEP_RERROR:
        m->ename = get_string(&r);
        break;
    case NINEP_TFLUSH:
        m->oldtag = get2(&r);
        break;
    case NINEP_TWALK:
        m->fid = get4(&r);
        m->newfid = get4(&r);
        m->nwname = get2(&r);
        if (m->nwname > NINEP_WALK_MAX)
            return NINEP_BAD;
        for (unsigned i = 0; i < m->nwname; i++)
            m->wname[i] = get_string(&r);
        break;
    case NINEP_RWALK:
        m->nwqid = get2(&r);
        if (m->nwqid > NINEP_WALK_MAX)
            return NINEP_BAD;
        for (unsigned i = 0; i < m->nwqid; i++)
            m->wqid[i] = get_qid(&r);
        break;
    case NINEP_TOPEN:
        m->fid = get4(&r);
        m->mode = get1(&r);
        break;
    case NINEP_ROPEN:
    case NINEP_RCREATE:
        m->qid = get_qid(&r);
        m->iounit = get4(&r);
        break;
    case NINEP_TCREATE:
        m->fid = get4(&r);
        m->name = get_string(&r);
        m->perm = get4(&r);
        m->mode = get1(&r);
        break;
    case NINEP_TREAD:
        m->fid = get4(&r);
        m->offset = get(&r, 8);
        m->count = get4(&r);
        break;
    case NINEP_RREAD:
        m->count = get4(&r);
        m->data = take(&r, m->count);
        break;
    case NINEP_TWRITE:
        m->fid = get4(&r);
        m->offset = get(&r, 8);
        m->count = get4(&r);
        m->data = take(&r, m->count);
        break;
    case NINEP_RWRITE:
        m->count = get4(&r);
        break;
    case NINEP_TCLUNK:
    case NINEP_TREMOVE:
    case NINEP_TSTAT:
        m->fid = get4(&r);
        break;
    case NINEP_RSTAT:
        get_counted_stat(&r, &m->stat);
        break;
    case NINEP_TWSTAT:
        m->fid = get4(&r);
        get_counted_stat(&r, &m->stat);
        break;
    case NINEP_RFLUSH:
    case NINEP_RCLUNK:
    case NINEP_RREMOVE:
    case NINEP_RWSTAT:
        break;
    default:
        return NINEP_UNKNOWN;
    }
    return r.bad || r.left ? NINEP_BAD : NINEP_OK;
}

// ---- writing ----

struct writer {
    uint8_t *out;
    size_t capacity, at;
    bool full;
};

static uint8_t *room(struct writer *w, size_t n)
{
    if (w->full || n > w->capacity - w->at) {
        w->full = true;
        return nullptr;
    }
    uint8_t *p = w->out + w->at;
    w->at += n;
    return p;
}

static void put(struct writer *w, uint64_t v, unsigned bytes)
{
    uint8_t *p = room(w, bytes);
    for (unsigned i = 0; p && i < bytes; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static void put_bytes(struct writer *w, const void *data, size_t n)
{
    uint8_t *p = room(w, n);
    if (p && n && p != data)
        memcpy(p, data, n);
}

static void put_string(struct writer *w, struct ninep_str s)
{
    put(w, s.n, 2);
    put_bytes(w, s.s, s.n);
}

static void put_qid(struct writer *w, struct ninep_qid q)
{
    put(w, q.type, 1);
    put(w, q.version, 4);
    put(w, q.path, 8);
}

size_t ninep_stat_encode(const struct ninep_stat *s, uint8_t *out, size_t capacity)
{
    size_t size = 39 + 4 * 2 + (size_t)s->name.n + s->uid.n + s->gid.n + s->muid.n;
    if (size > UINT16_MAX || size + 2 > capacity)
        return 0;
    struct writer w = {out, capacity, 0, false};
    put(&w, size, 2);
    put(&w, s->type, 2);
    put(&w, s->dev, 4);
    put_qid(&w, s->qid);
    put(&w, s->mode, 4);
    put(&w, s->atime, 4);
    put(&w, s->mtime, 4);
    put(&w, s->length, 8);
    put_string(&w, s->name);
    put_string(&w, s->uid);
    put_string(&w, s->gid);
    put_string(&w, s->muid);
    return w.full ? 0 : w.at;
}

static void put_counted_stat(struct writer *w, const struct ninep_stat *s)
{
    uint8_t *count = room(w, 2);
    if (!count)
        return;
    size_t n = ninep_stat_encode(s, w->out + w->at, w->capacity - w->at);
    if (!n || n > UINT16_MAX) {
        w->full = true;
        return;
    }
    count[0] = (uint8_t)n;
    count[1] = (uint8_t)(n >> 8);
    w->at += n;
}

size_t ninep_encode(const struct ninep_msg *m, uint8_t *out, size_t capacity)
{
    struct writer w = {out, capacity, 0, false};
    uint8_t *size = room(&w, 4);
    put(&w, m->type, 1);
    put(&w, m->tag, 2);
    switch (m->type) {
    case NINEP_TVERSION:
    case NINEP_RVERSION:
        put(&w, m->msize, 4);
        put_string(&w, m->version);
        break;
    case NINEP_TAUTH:
        put(&w, m->afid, 4);
        put_string(&w, m->uname);
        put_string(&w, m->aname);
        break;
    case NINEP_TATTACH:
        put(&w, m->fid, 4);
        put(&w, m->afid, 4);
        put_string(&w, m->uname);
        put_string(&w, m->aname);
        break;
    case NINEP_RAUTH:
    case NINEP_RATTACH:
        put_qid(&w, m->qid);
        break;
    case NINEP_RERROR:
        put_string(&w, m->ename);
        break;
    case NINEP_TFLUSH:
        put(&w, m->oldtag, 2);
        break;
    case NINEP_TWALK:
        if (m->nwname > NINEP_WALK_MAX)
            return 0;
        put(&w, m->fid, 4);
        put(&w, m->newfid, 4);
        put(&w, m->nwname, 2);
        for (unsigned i = 0; i < m->nwname; i++)
            put_string(&w, m->wname[i]);
        break;
    case NINEP_RWALK:
        if (m->nwqid > NINEP_WALK_MAX)
            return 0;
        put(&w, m->nwqid, 2);
        for (unsigned i = 0; i < m->nwqid; i++)
            put_qid(&w, m->wqid[i]);
        break;
    case NINEP_TOPEN:
        put(&w, m->fid, 4);
        put(&w, m->mode, 1);
        break;
    case NINEP_ROPEN:
    case NINEP_RCREATE:
        put_qid(&w, m->qid);
        put(&w, m->iounit, 4);
        break;
    case NINEP_TCREATE:
        put(&w, m->fid, 4);
        put_string(&w, m->name);
        put(&w, m->perm, 4);
        put(&w, m->mode, 1);
        break;
    case NINEP_TREAD:
        put(&w, m->fid, 4);
        put(&w, m->offset, 8);
        put(&w, m->count, 4);
        break;
    case NINEP_RREAD:
        put(&w, m->count, 4);
        put_bytes(&w, m->data, m->count);
        break;
    case NINEP_TWRITE:
        put(&w, m->fid, 4);
        put(&w, m->offset, 8);
        put(&w, m->count, 4);
        put_bytes(&w, m->data, m->count);
        break;
    case NINEP_RWRITE:
        put(&w, m->count, 4);
        break;
    case NINEP_TCLUNK:
    case NINEP_TREMOVE:
    case NINEP_TSTAT:
        put(&w, m->fid, 4);
        break;
    case NINEP_RSTAT:
        put_counted_stat(&w, &m->stat);
        break;
    case NINEP_TWSTAT:
        put(&w, m->fid, 4);
        put_counted_stat(&w, &m->stat);
        break;
    case NINEP_RFLUSH:
    case NINEP_RCLUNK:
    case NINEP_RREMOVE:
    case NINEP_RWSTAT:
        break;
    default:
        return 0;
    }
    if (w.full)
        return 0;
    for (unsigned i = 0; i < 4; i++)
        size[i] = (uint8_t)(w.at >> (8 * i));
    return w.at;
}
