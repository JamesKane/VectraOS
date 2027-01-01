// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <nineimport/nineimport.h>

// A node of the remote tree, as long as the node tree has it.
struct entry {
    struct ni *ni;
    struct entry *prev, *next;     // all of an import's
    struct entry *child, *sibling; // in the tree; not of one that was taken out
    struct treenode *n;
    uint64_t serial;                   // what its listing job is known by
    uint64_t listed, failed_at, asked; // stamps
    int32_t failed;
    bool listing, starved, woken, dir, gone;
    uint64_t qid, length;
    uint16_t path_length;
    char path[]; // from the remote root
};

// What one fid on a file has.
struct open {
    struct entry *entry;
    struct open *prev, *next;
    uint64_t serial, epoch;
    uint32_t fid;
    bool opened, job, orphan, have;
    int32_t error;
    uint64_t offset; // of the read asked for, or had
    const uint8_t *data;
    size_t length;
};

struct ni {
    struct ni_config config;
    struct nodetree *tree;
    struct nc *client; // null: no connection
    struct entry *root, *all;
    struct open *opens;
    uint64_t serial, epoch;
    uint32_t nodes;
    uint32_t refs; // entries, and the owner
};

static void *alloc(struct ni *ni, size_t size)
{
    return ni->config.heap.alloc(ni->config.heap.ctx, size);
}

static void unref(struct ni *ni)
{
    if (!--ni->refs)
        ni->config.heap.free(ni->config.heap.ctx, ni);
}

// The node tree has let a node go: no fid names it.
static void released(void *ctx)
{
    struct entry *e = ctx;
    struct ni *ni = e->ni;
    if (e->prev)
        e->prev->next = e->next;
    else
        ni->all = e->next;
    if (e->next)
        e->next->prev = e->prev;
    ni->nodes--;
    ni->config.heap.free(ni->config.heap.ctx, e);
    unref(ni);
}

static enum node_error fill(void *ctx, struct treenode *dir, uint64_t since);
static const struct nodetree_file_ops file_ops;

static struct entry *entry_new(struct ni *ni, struct entry *parent, const char *name, size_t n,
                               bool dir)
{
    size_t length = parent ? parent->path_length + (parent->path_length != 0) + n : 0;
    if (length > NC_PATH)
        return nullptr;
    struct entry *e = alloc(ni, sizeof *e + length + 1);
    if (!e)
        return nullptr;
    e->ni = ni;
    e->dir = dir;
    e->serial = ++ni->serial;
    e->path_length = (uint16_t)length;
    if (parent) {
        size_t at = parent->path_length;
        memcpy(e->path, parent->path, at);
        if (at)
            e->path[at++] = '/';
        memcpy(e->path + at, name, n);
    }
    return e;
}

static void entry_add(struct ni *ni, struct entry *e, struct treenode *n)
{
    e->n = n;
    e->next = ni->all;
    if (ni->all)
        ni->all->prev = e;
    ni->all = e;
    ni->nodes++;
    ni->refs++;
    nodetree_on_free(n, released, e);
}

struct ni *ni_new(const struct ni_config *config, struct nodetree *tree, struct treenode *parent,
                  const char *name)
{
    struct ni *ni = config->heap.alloc(config->heap.ctx, sizeof *ni);
    if (!ni)
        return nullptr;
    ni->config = *config;
    ni->tree = tree;
    ni->refs = 1;
    struct entry *e = entry_new(ni, nullptr, "", 0, true);
    struct treenode *n = e ? nodetree_add_lazy_dir(parent, name, fill, e) : nullptr;
    if (!n) {
        if (e)
            config->heap.free(config->heap.ctx, e);
        config->heap.free(config->heap.ctx, ni);
        return nullptr;
    }
    nodetree_set_rights(n, NODE_RIGHTS_READ);
    entry_add(ni, e, n);
    ni->root = e;
    return ni;
}

// ---- directories ----

static enum node_error fill(void *ctx, struct treenode *dir, uint64_t since)
{
    (void)dir;
    struct entry *e = ctx;
    struct ni *ni = e->ni;
    if (!ni->client)
        return NODE_ERROR_DISCONNECTED;
    if (e->listed && e->listed >= since)
        return NODE_OK;
    if (e->failed && e->failed_at >= since)
        return (enum node_error)e->failed;
    if (!e->listing) {
        uint64_t stamp = nodetree_stamp(ni->tree);
        if (!nc_list(ni->client, e->path, e->path_length, e->serial)) {
            if (!nc_waiting(ni->client))
                return NODE_ERROR_IO; // too deep for one walk: no job will free
            e->starved = true;
        } else {
            e->listing = true;
            e->asked = stamp;
            ni->config.kick(ni->config.ctx);
        }
    }
    return NODETREE_PENDING;
}

// Takes e's children out of the list, each with all below it, and the nodes out
// of the tree.
static void drop_entry(struct entry *e)
{
    // Unlinked first, leaves first: a node may be freed as it goes.
    while (e->child) {
        struct entry *c = e->child;
        struct entry *up = e;
        while (c->child) {
            up = c;
            c = c->child;
        }
        up->child = c->sibling;
        c->gone = true;
        nodetree_disconnect(c->n);
    }
}

static struct entry **find_child(struct entry *dir, const char *name, size_t n)
{
    size_t at = dir->path_length + (dir->path_length != 0);
    for (struct entry **c = &dir->child; *c; c = &(*c)->sibling) {
        if ((*c)->path_length - at == n && !memcmp((*c)->path + at, name, n))
            return c;
    }
    return nullptr;
}

// A listing, whole and checked by lib/nineclient.
static void apply(struct ni *ni, struct entry *dir, const uint8_t *data, size_t length)
{
    // What is listed moves to `kept`; what is left has gone.
    struct entry *kept = nullptr;
    for (size_t at = 0; at < length;) {
        struct ninep_stat s;
        size_t k = ninep_stat_decode(data + at, length - at, &s);
        if (!k)
            break;
        at += k;
        bool is_dir = s.qid.type & NINEP_QTDIR;
        struct entry *e = nullptr;
        struct entry **there = find_child(dir, s.name.s, s.name.n);
        if (there) {
            e = *there;
            *there = e->sibling;
            if (e->dir != is_dir || e->qid != s.qid.path) { // another file of that name
                drop_entry(e);
                e->gone = true;
                nodetree_disconnect(e->n);
                e = nullptr;
            }
        }
        if (!e) {
            bool twice = false;
            for (struct entry *c = kept; c && !twice; c = c->sibling) {
                size_t from = dir->path_length + (dir->path_length != 0);
                twice = c->path_length - from == s.name.n &&
                        !memcmp(c->path + from, s.name.s, s.name.n);
            }
            char name[NODE_MAX_NAME + 1];
            memcpy(name, s.name.s, s.name.n);
            name[s.name.n] = '\0';
            if (twice || ni->nodes >= NI_NODES || !(e = entry_new(ni, dir, name, s.name.n, is_dir)))
                continue;
            struct treenode *n = is_dir ? nodetree_add_lazy_dir(dir->n, name, fill, e)
                                        : nodetree_add_file(dir->n, name, &file_ops, e);
            if (!n) { // a name the tree does not take
                ni->config.heap.free(ni->config.heap.ctx, e);
                continue;
            }
            entry_add(ni, e, n);
            e->qid = s.qid.path;
        }
        e->length = s.length;
        nodetree_set_mtime(e->n, (int64_t)s.mtime * 1000000000);
        e->sibling = kept;
        kept = e;
    }
    while (dir->child) {
        struct entry *e = dir->child;
        dir->child = e->sibling;
        drop_entry(e);
        e->gone = true;
        nodetree_disconnect(e->n);
    }
    dir->child = kept;
}

// ---- files ----

static struct open *open_of(struct ni *ni, uint64_t serial)
{
    for (struct open *o = ni->opens; o; o = o->next) {
        if (o->serial == serial)
            return o;
    }
    return nullptr;
}

static void open_free(struct ni *ni, struct open *o)
{
    if (o->prev)
        o->prev->next = o->next;
    else
        ni->opens = o->next;
    if (o->next)
        o->next->prev = o->prev;
    ni->config.heap.free(ni->config.heap.ctx, o);
}

static enum node_error file_open(void *ctx, void **out)
{
    struct entry *e = ctx;
    struct ni *ni = e->ni;
    struct open *o = alloc(ni, sizeof *o);
    if (!o)
        return NODE_ERROR_NO_SPACE;
    o->entry = e;
    o->serial = ++ni->serial;
    o->epoch = ni->epoch;
    o->next = ni->opens;
    if (ni->opens)
        ni->opens->prev = o;
    ni->opens = o;
    *out = o;
    return NODE_OK;
}

static void file_close(void *ctx, void *open)
{
    struct entry *e = ctx;
    struct ni *ni = e->ni;
    struct open *o = open;
    if (o->job) {
        o->orphan = true; // its job's end lets the remote fid go
        return;
    }
    if (o->opened && ni->client && o->epoch == ni->epoch) {
        nc_clunk(ni->client, o->fid);
        ni->config.kick(ni->config.ctx);
    }
    open_free(ni, o);
}

static uint64_t file_size(void *ctx)
{
    return ((struct entry *)ctx)->length;
}

static enum node_error file_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    struct entry *e = ctx;
    struct ni *ni = e->ni;
    struct open *o = open;
    *count = 0;
    if (!ni->client || o->epoch != ni->epoch)
        return NODE_ERROR_DISCONNECTED;
    if (!max)
        return NODE_OK;
    if (o->error) {
        enum node_error error = (enum node_error)o->error;
        o->error = 0;
        return error;
    }
    if (o->have && o->offset == offset) {
        o->have = false;
        *count = o->length < max ? (uint32_t)o->length : max;
        if (*count)
            memcpy(buffer, o->data, *count);
        return NODE_OK;
    }
    if (!o->job) {
        bool begun = o->opened ? nc_read(ni->client, o->fid, offset, max, o->serial)
                               : nc_open(ni->client, e->path, e->path_length, o->serial);
        if (begun) {
            o->job = true;
            o->offset = offset;
            o->have = false; // what was fetched for another offset is gone
            ni->config.kick(ni->config.ctx);
        } else if (!nc_waiting(ni->client)) {
            return NODE_ERROR_IO;
        } else {
            e->starved = true;
        }
    }
    return NODETREE_PENDING;
}

// pure: a read by offset of the peer's file, so that what reads whole files
// (ns_read_file) reads these.
static const struct nodetree_file_ops file_ops = {.pure = true,
                                                  .size = file_size,
                                                  .open = file_open,
                                                  .close = file_close,
                                                  .read = file_read,
                                                  .size_hint = true};

// ---- waking ----

// Tries again the calls held on every node that `all` says, or that waited for a
// job. A call that ends may free nodes, so the list is gone through afresh.
static void wake(struct ni *ni, bool all)
{
    for (struct entry *e = ni->all; e; e = e->next)
        e->woken = !all && !e->starved;
    ni->refs++; // the last node may go in the middle
    for (struct entry *e = ni->all; e;) {
        if (e->woken) {
            e = e->next;
            continue;
        }
        e->woken = true;
        e->starved = false;
        nodetree_ready_node(e->n);
        e = ni->all;
    }
    unref(ni);
}

void ni_done(struct ni *ni, const struct nc_done *done)
{
    if (!ni->client)
        return;
    struct entry *e = nullptr;
    struct open *o = nullptr;
    if (done->op == NC_LIST) {
        for (e = ni->all; e && e->serial != done->ctx; e = e->next)
            ;
        if (e && !e->gone) {
            e->listing = false;
            if (done->error) {
                e->failed = done->error;
                e->failed_at = e->asked;
            } else {
                e->failed = 0;
                e->listed = e->asked;
                apply(ni, e, done->data, done->length);
            }
            nodetree_ready_node(e->n);
        } else if (e) {
            e->listing = false;
            nodetree_ready_node(e->n);
        }
    } else if (done->op == NC_OPEN || done->op == NC_READ) {
        o = open_of(ni, done->ctx);
        if (!o) {
            if (done->op == NC_OPEN && !done->error)
                nc_clunk(ni->client, done->fid);
        } else {
            o->job = false;
            if (done->op == NC_OPEN && !done->error) {
                o->opened = true;
                o->fid = done->fid;
            }
            if (o->orphan) {
                if (o->opened)
                    nc_clunk(ni->client, o->fid);
                open_free(ni, o);
            } else {
                o->error = done->error;
                if (done->op == NC_READ && !done->error) {
                    o->have = true;
                    o->data = done->data;
                    o->length = done->length;
                }
                uint64_t serial = o->serial;
                nodetree_ready_node(o->entry->n);
                // The bytes are the client's, and good only until now.
                if ((o = open_of(ni, serial)))
                    o->have = false;
            }
        }
    }
    wake(ni, false);
    ni->config.kick(ni->config.ctx);
}

// ---- the connection ----

void ni_connected(struct ni *ni, struct nc *client)
{
    ni->client = client;
    ni->root->listed = ni->root->failed_at = 0;
    ni->root->failed = 0;
    ni->root->listing = false;
    wake(ni, true);
}

void ni_lost(struct ni *ni)
{
    if (!ni->client)
        return;
    ni->client = nullptr;
    ni->epoch++;
    for (struct entry *e = ni->all; e; e = e->next)
        e->listing = false;
    for (struct open *o = ni->opens, *next; o; o = next) {
        next = o->next;
        o->job = o->have = false;
        if (o->orphan)
            open_free(ni, o);
    }
    wake(ni, true); // what is held answers disconnected
    drop_entry(ni->root);
}

void ni_remove(struct ni *ni)
{
    ni_lost(ni);
    ni->root->gone = true;
    nodetree_remove(ni->root->n);
    unref(ni); // the owner's
}
