// SPDX-License-Identifier: BSD-2-Clause
// The namespace (system §5): the mount table, resolution by longest prefix, the
// unions, and the directories that are only there because something is mounted
// below them.
#include "internal.h"

#define TIMEOUT UINT64_C(30000000000)

// ---- paths ----

// The absolute, cleaned form of path: no ".", "..", or empty names, and no
// trailing '/' but for the root.
static bool clean(const char *cwd, const char *path, char out[NS_PATH_MAX])
{
    size_t n = 0; // of "/a/b"; the root is n == 0
    const char *const parts[2] = {*path == '/' ? "" : cwd, path};
    for (unsigned k = 0; k < 2; k++) {
        const char *p = parts[k];
        while (*p) {
            while (*p == '/')
                p++;
            size_t length = 0;
            while (p[length] && p[length] != '/')
                length++;
            if (length == 2 && p[0] == '.' && p[1] == '.') {
                while (n && out[--n] != '/')
                    ;
            } else if (length && !(length == 1 && p[0] == '.')) {
                if (n + 1 + length >= NS_PATH_MAX)
                    return false;
                out[n++] = '/';
                memcpy(out + n, p, length);
                n += length;
            }
            p += length;
        }
    }
    if (!n)
        out[n++] = '/';
    out[n] = '\0';
    return true;
}

// What follows prefix in path, without its '/', or null if path is not at or
// below prefix. Both clean.
static const char *under(const char *prefix, const char *path)
{
    if (!prefix[1])
        return path + 1;
    size_t n = strlen(prefix);
    for (size_t i = 0; i < n; i++) {
        if (path[i] != prefix[i])
            return nullptr;
    }
    if (!path[n])
        return path + n;
    return path[n] == '/' ? path + n + 1 : nullptr;
}

static bool same(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a == *b;
}

// The mount with the longest path at or above `path`.
static struct mount *resolve(struct ns *ns, const char *path, const char **rest)
{
    struct mount *best = nullptr;
    size_t length = 0;
    for (uint32_t i = 0; i < ns->mounts; i++) {
        const char *r = under(ns->mount[i].path, path);
        if (r && strlen(ns->mount[i].path) >= length) {
            best = &ns->mount[i];
            length = strlen(best->path);
            *rest = r;
        }
    }
    return best;
}

static struct mount *mount_at(struct ns *ns, const char *path)
{
    for (uint32_t i = 0; i < ns->mounts; i++) {
        if (same(ns->mount[i].path, path))
            return &ns->mount[i];
    }
    return nullptr;
}

// A directory because of what is mounted below it.
static bool synthetic(const struct ns *ns, const char *path)
{
    if (!path[1])
        return true;
    for (uint32_t i = 0; i < ns->mounts; i++) {
        const char *r = under(path, ns->mount[i].path);
        if (r && *r)
            return true;
    }
    return false;
}

static char *duplicate(const char *s)
{
    size_t n = strlen(s) + 1;
    char *copy = vx_alloc(n);
    if (copy)
        memcpy(copy, s, n);
    return copy;
}

// subpath and rest as one path under a root; either may be empty.
static bool join(const char *subpath, const char *rest, char out[NS_PATH_MAX])
{
    size_t a = strlen(subpath), b = strlen(rest);
    if (a + 1 + b >= NS_PATH_MAX)
        return false;
    memcpy(out, subpath, a);
    if (a && b)
        out[a++] = '/';
    memcpy(out + a, rest, b + 1);
    return true;
}

// ---- one batch by path ----

// Adds the operations on the fid the walk bound.
typedef void build_fn(struct node_builder *b, uint32_t fid, void *arg);

struct run {
    struct conn *conn;
    uint32_t fid, instance;
    const struct node_batch_reply *reply; // good until the conn's next call
    uint32_t walks;                       // results[walks] is the first of build's
    bool walked;                          // the walk itself succeeded
};

// Walks to path under the member's root and runs what build adds, on a session
// that is made again as §5.1 says. keep: the fid stays bound.
static int32_t run(struct ns_hub *hub, struct conn *c, const char *path, build_fn *build, void *arg,
                   bool safe, bool keep, struct run *r)
{
    *r = (struct run){.conn = c};
    int32_t result = 0;
    for (unsigned attempt = 0;; attempt++) {
        enum vx_status status = ns_conn_ready(hub, c);
        if (status != VX_OK) {
            result = -(int32_t)status;
            // An attach has no effect to lose.
            if (ns_retry(hub, c, &result, true, attempt))
                continue;
            return result;
        }
        uint32_t fid = ns_fid_new(c), instance = c->instance;
        if (!fid)
            return NODE_ERROR_NO_SPACE;
        node_build(&c->batch);
        r->walks = ns_build_walk(&c->batch, fid, path);
        if (build && r->walks)
            build(&c->batch, fid, arg);
        if (!keep)
            node_build_clunk(&c->batch, fid);
        if (!r->walks || c->batch.full) {
            ns_fid_free(c, fid);
            return NODE_ERROR_TOO_MANY_NAMES;
        }
        result = ns_send(hub, c, &r->reply, ns_deadline(hub));
        if (result) {
            bool again = ns_retry(hub, c, &result, safe, attempt);
            ns_clunk(hub, c, fid, instance); // it may have been bound
            if (again)
                continue;
            return result;
        }
        result = node_reply_check(&c->batch, r->reply);
        if (result) {
            // A reply that is neither a failure nor what was asked leaves
            // unsaid what ran: the fid may be bound.
            const struct node_failure *failure = r->reply->failure;
            r->walked = !failure || failure->index >= r->walks;
            if (!failure || failure->index)
                ns_clunk(hub, c, fid, instance);
            else
                ns_fid_free(c, fid);
            return result;
        }
        r->walked = true;
        r->fid = fid;
        r->instance = instance;
        if (!keep)
            ns_fid_free(c, fid);
        return 0;
    }
}

// Whether a union goes on to its next member.
static bool falls_through(const struct run *r, int32_t result)
{
    return !r->walked && (result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY);
}

// The first member of the mount that holds rest.
static int32_t first_holding(struct ns *ns, struct mount *m, const char *rest, build_fn *build,
                             void *arg, bool safe, bool keep, struct run *r)
{
    int32_t result = NODE_ERROR_NOT_FOUND;
    for (uint32_t i = 0; i < m->count; i++) {
        char path[NS_PATH_MAX];
        if (!join(m->member[i].subpath, rest, path))
            return NODE_ERROR_TOO_MANY_NAMES;
        result = run(ns->hub, m->member[i].conn, path, build, arg, safe, keep, r);
        if (!falls_through(r, result))
            return result;
    }
    return result;
}

// ---- the table ----

static void drop_member(struct ns_hub *hub, struct member *m)
{
    ns_conn_put(hub, m->conn);
    vx_free(m->subpath);
}

static bool copy_member(struct member *out, const struct member *from, const char *rest,
                        uint32_t flags)
{
    char path[NS_PATH_MAX];
    if (!join(from->subpath, rest, path))
        return false;
    char *subpath = duplicate(path);
    if (!subpath)
        return false;
    *out = (struct member){from->conn, subpath, flags};
    from->conn->refs++;
    return true;
}

// The mount at path, made if there is none. Before and after are added to what
// the path names now, so a new mount starts with that.
static struct mount *mount_for(struct ns *ns, const char *path, enum ns_place place)
{
    struct mount *m = mount_at(ns, path);
    if (m)
        return m;
    if (ns->mounts == NS_MOUNTS_MAX)
        return nullptr;
    const char *rest = "";
    const struct mount *covering = place == NS_REPLACE ? nullptr : resolve(ns, path, &rest);
    m = &ns->mount[ns->mounts];
    *m = (struct mount){.path = duplicate(path)};
    if (!m->path)
        return nullptr;
    for (uint32_t i = 0; covering && i < covering->count; i++) {
        if (copy_member(&m->member[m->count], &covering->member[i], rest,
                        covering->member[i].flags))
            m->count++;
    }
    ns->mounts++;
    return m;
}

static void unmount_one(struct ns *ns, struct mount *m)
{
    for (uint32_t i = 0; i < m->count; i++)
        drop_member(ns->hub, &m->member[i]);
    vx_free(m->path);
    *m = ns->mount[--ns->mounts];
}

// Puts `count` members at path. They are the table's from here, also on failure.
static int32_t place_members(struct ns *ns, const char *path, struct member *add, uint32_t count,
                             enum ns_place place)
{
    struct mount *m = mount_for(ns, path, place);
    if (!m || (place != NS_REPLACE && m->count + count > NS_UNION_MAX)) {
        for (uint32_t i = 0; i < count; i++)
            drop_member(ns->hub, &add[i]);
        return NODE_ERROR_NO_SPACE;
    }
    if (place == NS_REPLACE) {
        for (uint32_t i = 0; i < m->count; i++)
            drop_member(ns->hub, &m->member[i]);
        m->count = 0;
    }
    uint32_t at = place == NS_BEFORE ? 0 : m->count;
    for (uint32_t i = m->count; i > at; i--)
        m->member[i - 1 + count] = m->member[i - 1];
    for (uint32_t i = 0; i < count; i++)
        m->member[at + i] = add[i];
    m->count += count;
    return 0;
}

int32_t ns_mount(struct ns *ns, struct handle service, const char *subpath, const char *path,
                 enum ns_place place, uint32_t flags)
{
    char at[NS_PATH_MAX], sub[NS_PATH_MAX];
    if (ns->sealed || !service.value || !clean(ns->cwd, path, at) ||
        !clean("/", subpath ? subpath : "", sub)) {
        if (service.value)
            vx_close(&service);
        return ns->sealed ? NODE_ERROR_DENIED : NODE_ERROR_INVALID;
    }
    struct conn *c = ns_conn_new(ns->hub, service);
    if (!c)
        return NODE_ERROR_NO_SPACE;
    c->refs = 1;
    struct member m = {c, duplicate(sub + 1), flags};
    if (!m.subpath) {
        ns_conn_put(ns->hub, c);
        return NODE_ERROR_NO_SPACE;
    }
    return place_members(ns, at, &m, 1, place);
}

int32_t ns_bind(struct ns *ns, const char *from, const char *path, enum ns_place place,
                uint32_t flags)
{
    char source[NS_PATH_MAX], at[NS_PATH_MAX];
    if (!clean(ns->cwd, from, source) || !clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    const char *rest = "";
    struct mount *m = resolve(ns, source, &rest);
    if (!m)
        return NODE_ERROR_NOT_FOUND;
    // At a mount point, the whole union; below one, the member that has it.
    uint32_t first = 0, last = m->count;
    if (*rest) {
        int32_t result = NODE_ERROR_NOT_FOUND;
        for (; first < m->count; first++) {
            char under_root[NS_PATH_MAX];
            struct run r;
            if (!join(m->member[first].subpath, rest, under_root))
                return NODE_ERROR_TOO_MANY_NAMES;
            result =
                run(ns->hub, m->member[first].conn, under_root, nullptr, nullptr, true, false, &r);
            if (!falls_through(&r, result))
                break;
        }
        if (result)
            return result;
        last = first + 1;
    }
    struct member add[NS_UNION_MAX];
    uint32_t count = 0;
    for (uint32_t i = first; i < last; i++) {
        if (!copy_member(&add[count], &m->member[i], rest, flags)) {
            while (count)
                drop_member(ns->hub, &add[--count]);
            return NODE_ERROR_NO_SPACE;
        }
        count++;
    }
    return place_members(ns, at, add, count, place);
}

int32_t ns_unmount(struct ns *ns, const char *path)
{
    char at[NS_PATH_MAX];
    struct mount *m = clean(ns->cwd, path, at) ? mount_at(ns, at) : nullptr;
    if (!m)
        return NODE_ERROR_NOT_FOUND;
    unmount_one(ns, m);
    return 0;
}

void ns_seal(struct ns *ns)
{
    ns->sealed = true;
}

bool ns_sealed(const struct ns *ns)
{
    return ns->sealed;
}

struct ns *ns_new(const struct ns_config *config)
{
    struct ns *ns = vx_alloc(sizeof *ns);
    struct ns_hub *hub = vx_alloc(sizeof *hub);
    if (!ns || !hub || vx_waitset_create(&hub->set) != VX_OK) {
        vx_free(ns);
        vx_free(hub);
        return nullptr;
    }
    hub->refs = 1;
    hub->namespaces = 1;
    hub->self = config->self;
    hub->timeout = config->timeout ? config->timeout : TIMEOUT;
    ns->hub = hub;
    ns->cwd[0] = '/';
    return ns;
}

void ns_free(struct ns *ns)
{
    // A ring is finished before its namespace goes, or a failed write is never
    // heard of (§4.5).
    if (!--ns->hub->namespaces && ns->hub->rings && VX_DEBUG)
        panic("ns: %u bulk rings were not closed", ns->hub->rings);
    while (ns->mounts)
        unmount_one(ns, &ns->mount[0]);
    ns_hub_put(ns->hub);
    vx_free(ns);
}

struct ns *ns_clone(struct ns *ns)
{
    struct ns *copy = vx_alloc(sizeof *copy);
    if (!copy)
        return nullptr;
    copy->hub = ns->hub;
    copy->hub->refs++;
    copy->hub->namespaces++;
    copy->sealed = ns->sealed;
    memcpy(copy->cwd, ns->cwd, sizeof copy->cwd);
    for (uint32_t i = 0; i < ns->mounts; i++) {
        const struct mount *from = &ns->mount[i];
        struct mount *to = &copy->mount[copy->mounts];
        to->path = duplicate(from->path);
        if (!to->path) {
            ns_free(copy);
            return nullptr;
        }
        copy->mounts++;
        for (uint32_t k = 0; k < from->count; k++) {
            if (!copy_member(&to->member[k], &from->member[k], "", from->member[k].flags)) {
                ns_free(copy);
                return nullptr;
            }
            to->count++;
        }
    }
    return copy;
}

int32_t ns_chdir(struct ns *ns, const char *path)
{
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    struct ns_stat s;
    int32_t result = ns_stat(ns, at, &s);
    if (result)
        return result;
    if (s.qid.kind != NODE_KIND_DIRECTORY)
        return NODE_ERROR_NOT_DIRECTORY;
    memcpy(ns->cwd, at, strlen(at) + 1);
    return 0;
}

const char *ns_cwd(const struct ns *ns)
{
    return ns->cwd;
}

uint32_t ns_members(const struct ns *ns, struct ns_member *out, uint32_t max)
{
    uint32_t n = 0;
    for (uint32_t i = 0; i < ns->mounts; i++) {
        const struct mount *m = &ns->mount[i];
        for (uint32_t k = 0; k < m->count; k++, n++) {
            if (n < max)
                out[n] = (struct ns_member){m->member[k].conn->service, m->path,
                                            m->member[k].subpath, m->member[k].flags};
        }
    }
    return n;
}

struct ns *ns_from_startup(void)
{
    struct ns *ns = ns_new(&(struct ns_config){.self = vx_self()});
    struct vx_startup_entry e;
    for (unsigned i = 0; ns && vx_startup_entry(i, &e); i++) {
        if (e.type != VX_START_NSDIR)
            continue;
        const char *path = vx_startup_name(e.arg), *subpath = vx_startup_name(e.arg + 1);
        struct handle mine = {};
        // The runtime keeps the block's handle: the namespace closes its own.
        if (!path || !subpath ||
            vx_duplicate(e.handle, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL, &mine) != VX_OK)
            continue;
        char at[NS_PATH_MAX];
        enum ns_place place = clean("/", path, at) && mount_at(ns, at) ? NS_AFTER : NS_REPLACE;
        ns_mount(ns, mine, subpath, path, place, e.flags & VX_STARTUP_NS_CREATE ? NS_CREATE : 0);
    }
    if (ns) {
        if (!clean("/", vx_cwd(), ns->cwd))
            memcpy(ns->cwd, "/", 2);
        ns->sealed = vx_startup_sealed();
    }
    return ns;
}

// ---- stat and list ----

static void build_stat(struct node_builder *b, uint32_t fid, void *arg)
{
    (void)arg;
    node_build_stat(b, fid, NODE_FIELDS_SIZE | NODE_FIELDS_MTIME);
}

static const struct ns_stat made_up = {.qid = {.kind = NODE_KIND_DIRECTORY}};

static void build_export(struct node_builder *b, uint32_t fid, void *arg)
{
    (void)arg;
    node_build_export(b, fid);
}

int32_t ns_connect(struct ns *ns, const char *path, struct handle *out)
{
    *out = (struct handle){};
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    const char *rest;
    struct mount *m = resolve(ns, at, &rest);
    if (!m)
        return NODE_ERROR_NOT_FOUND;
    struct run r;
    // Not safe to run twice: each run would leave a connection.
    int32_t result = first_holding(ns, m, rest, build_export, nullptr, false, false, &r);
    if (result)
        return result;
    struct wire_handles *handles = &r.conn->reply.handles;
    if (handles->count != 1)
        return NODE_ERROR_IO;
    *out = handles->handle[0];
    handles->handle[0] = (struct handle){};
    return out->value ? 0 : NODE_ERROR_IO;
}

int32_t ns_stat(struct ns *ns, const char *path, struct ns_stat *out)
{
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    const char *rest;
    struct mount *m = resolve(ns, at, &rest);
    int32_t result = NODE_ERROR_NOT_FOUND;
    if (m) {
        struct run r;
        result = first_holding(ns, m, rest, build_stat, nullptr, true, false, &r);
        if (!result) {
            const struct node_stat *s = &r.reply->results.data[r.walks].stat->stat;
            *out = (struct ns_stat){s->qid, s->size, s->mtime};
            return 0;
        }
    }
    if ((result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY) &&
        synthetic(ns, at)) {
        *out = made_up;
        return 0;
    }
    return result;
}

struct name {
    struct name *next;
    enum node_kind kind;
    char text[];
};

struct names {
    struct name *first, *last;
};

static bool add_name(struct names *list, const char *name, size_t n, enum node_kind kind)
{
    for (const struct name *at = list->first; at; at = at->next) {
        if (strlen(at->text) == n && !memcmp(at->text, name, n))
            return true; // the first wins
    }
    struct name *entry = vx_alloc(sizeof *entry + n + 1);
    if (!entry)
        return false;
    entry->kind = kind;
    memcpy(entry->text, name, n);
    if (list->last)
        list->last->next = entry;
    else
        list->first = entry;
    list->last = entry;
    return true;
}

// The most entries one member of a directory is read for.
#define LIST_MAX 65536

struct page {
    uint64_t cursor;
};

static void build_readdir(struct node_builder *b, uint32_t fid, void *arg)
{
    node_build_readdir(b, fid, ((struct page *)arg)->cursor, NODE_MAX_PAGE_ENTRIES,
                       NODE_FIELDS_NAME);
}

// One member's entries, page by page. A page of a new server instance does not
// follow on from the last: from the start again, the names kept once.
static int32_t list_member(struct ns_hub *hub, struct conn *c, const char *path, struct names *list,
                           struct run *r)
{
    struct page page = {};
    uint64_t deadline = ns_deadline(hub), seen = 0;
    for (unsigned restarts = 0;;) {
        // A server that never says done is not listened to for ever.
        if (ns_now() >= deadline)
            return -(int32_t)VX_TIMED_OUT;
        uint32_t instance = c->instance;
        int32_t result = run(hub, c, path, build_readdir, &page, true, false, r);
        if (result)
            return result;
        if (c->instance != instance && page.cursor && restarts++ < 2) {
            page.cursor = 0;
            continue;
        }
        const struct node_outcome_readdir *out = r->reply->results.data[r->walks].readdir;
        uint64_t from = page.cursor;
        if (out->entries.count > LIST_MAX - seen)
            return NODE_ERROR_IO;
        seen += out->entries.count;
        for (uint64_t i = 0; i < out->entries.count; i++) {
            const struct node_stat *s = &out->entries.data[i];
            if (!add_name(list, s->name.data, s->name.count, s->qid.kind))
                return NODE_ERROR_NO_SPACE;
            page.cursor = s->qid.path;
        }
        if (out->done || !out->entries.count)
            return 0;
        if (page.cursor == from)
            return NODE_ERROR_IO; // the same page again
    }
}

int32_t ns_list(struct ns *ns, const char *path, ns_entry_fn *entry, void *ctx)
{
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    struct names list = {};
    const char *rest = "";
    struct mount *m = resolve(ns, at, &rest);
    int32_t result = 0;
    bool held = false;
    for (uint32_t i = 0; m && i < m->count; i++) {
        char under_root[NS_PATH_MAX];
        struct run r;
        if (!join(m->member[i].subpath, rest, under_root)) {
            result = NODE_ERROR_TOO_MANY_NAMES;
            break;
        }
        result = list_member(ns->hub, m->member[i].conn, under_root, &list, &r);
        if (falls_through(&r, result))
            continue;
        if (result)
            break;
        held = true;
        if (*rest) // below the mount point there is no union
            break;
    }
    if (held && (result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY))
        result = 0;
    if (!held && synthetic(ns, at) &&
        (!result || result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY))
        result = 0;
    else if (!held && !result)
        result = NODE_ERROR_NOT_FOUND;
    for (uint32_t i = 0; !result && i < ns->mounts; i++) {
        const char *below = under(at, ns->mount[i].path);
        if (!below || !*below)
            continue;
        size_t n = 0;
        while (below[n] && below[n] != '/')
            n++;
        if (!add_name(&list, below, n, NODE_KIND_DIRECTORY))
            result = NODE_ERROR_NO_SPACE;
    }
    while (list.first) {
        struct name *n = list.first;
        list.first = n->next;
        if (!result)
            entry(ctx, n->text, n->kind);
        vx_free(n);
    }
    return result;
}

// ---- open files ----

static struct ns_file *new_file(struct ns *ns, struct conn *c, uint32_t fid, uint32_t instance)
{
    struct ns_file *f = vx_alloc(sizeof *f);
    if (!f)
        return nullptr;
    *f = (struct ns_file){ns->hub, c, fid, instance};
    ns->hub->refs++;
    if (c)
        c->refs++;
    return f;
}

static int32_t opened(struct ns *ns, const struct run *r, struct ns_file **out)
{
    *out = new_file(ns, r->conn, r->fid, r->instance);
    if (*out)
        return 0;
    ns_clunk(ns->hub, r->conn, r->fid, r->instance);
    return NODE_ERROR_NO_SPACE;
}

int32_t ns_open(struct ns *ns, const char *path, struct ns_file **out)
{
    *out = nullptr;
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    const char *rest;
    struct mount *m = resolve(ns, at, &rest);
    int32_t result = NODE_ERROR_NOT_FOUND;
    if (m) {
        struct run r;
        result = first_holding(ns, m, rest, nullptr, nullptr, true, true, &r);
        if (!result)
            return opened(ns, &r, out);
    }
    if ((result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY) &&
        synthetic(ns, at)) {
        *out = new_file(ns, nullptr, 0, 0);
        return *out ? 0 : NODE_ERROR_NO_SPACE;
    }
    return result;
}

struct creation {
    const char *name;
    enum node_kind kind;
    bool exclusive;
};

static void build_create(struct node_builder *b, uint32_t fid, void *arg)
{
    const struct creation *c = arg;
    node_build_create(b, fid, fid, c->name, c->kind, c->exclusive);
}

// Splits a clean path that is not the root into its directory and last name.
static const char *split(char *path)
{
    size_t n = strlen(path);
    while (path[n - 1] != '/')
        n--;
    const char *name = path + n;
    if (n > 1)
        path[n - 1] = '\0';
    return name;
}

int32_t ns_create(struct ns *ns, const char *path, enum node_kind kind, bool exclusive,
                  struct ns_file **out)
{
    *out = nullptr;
    char at[NS_PATH_MAX], name[NODE_MAX_NAME + 1];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    if (!at[1] || mount_at(ns, at))
        return NODE_ERROR_EXISTS;
    const char *last = split(at);
    if (strlen(last) > NODE_MAX_NAME)
        return NODE_ERROR_BAD_NAME;
    memcpy(name, last, strlen(last) + 1);
    const char *dir = at; // split cut the name off

    const char *rest;
    struct mount *m = resolve(ns, dir, &rest);
    if (!m)
        return synthetic(ns, dir) ? NODE_ERROR_DENIED : NODE_ERROR_NOT_FOUND;
    struct creation c = {name, kind, exclusive};
    struct run r;
    int32_t result = NODE_ERROR_DENIED;
    if (!*rest) {
        // At the mount point: the first member that takes what is created.
        for (uint32_t i = 0; i < m->count; i++) {
            if (m->member[i].flags & NS_CREATE) {
                result = run(ns->hub, m->member[i].conn, m->member[i].subpath, build_create, &c,
                             false, true, &r);
                break;
            }
        }
    } else {
        result = first_holding(ns, m, rest, build_create, &c, false, true, &r);
    }
    return result ? result : opened(ns, &r, out);
}

static void build_remove(struct node_builder *b, uint32_t fid, void *arg)
{
    (void)arg;
    node_build_remove(b, fid);
}

int32_t ns_remove(struct ns *ns, const char *path)
{
    char at[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return NODE_ERROR_INVALID;
    const char *rest;
    struct mount *m = resolve(ns, at, &rest);
    if (!m || !*rest)
        return NODE_ERROR_DENIED; // a mount point is not removed through here
    struct run r;
    return first_holding(ns, m, rest, build_remove, nullptr, false, false, &r);
}

// A call on a file's own fid failed. REVOKED: the session is no more, and the
// fid with it. CANCELED: the server dropped the call or died under it, so it may
// have run: the caller is told stale (§5.1), and whether the fid outlived it
// shows on the next call.
static int32_t file_failed(struct ns_file *f, int32_t result)
{
    if (result != -(int32_t)VX_REVOKED && result != -(int32_t)VX_CANCELED)
        return result;
    if ((result == -(int32_t)VX_REVOKED || session_client_gone(&f->conn->client)) &&
        f->conn->instance == f->instance)
        ns_conn_reset(f->hub, f->conn);
    return NODE_ERROR_STALE;
}

static int32_t file_ready(struct ns_file *f)
{
    if (!f->conn)
        return NODE_ERROR_IS_DIRECTORY;
    if (f->conn->instance == f->instance && f->conn->client.session.value &&
        session_client_gone(&f->conn->client))
        ns_conn_reset(f->hub, f->conn);
    return f->conn->instance == f->instance ? 0 : NODE_ERROR_STALE;
}

static int32_t file_send(struct ns_file *f, const struct node_batch_reply **reply, uint32_t flags)
{
    uint64_t deadline = flags & NODE_IO_FLAGS_WAIT ? 0 : ns_deadline(f->hub);
    int32_t result = ns_send(f->hub, f->conn, reply, deadline);
    if (result)
        return file_failed(f, result);
    return node_reply_check(&f->conn->batch, *reply);
}

int32_t ns_read(struct ns_file *f, uint64_t offset, void *buffer, uint32_t size, uint32_t flags,
                uint32_t *got)
{
    *got = 0;
    int32_t result = file_ready(f);
    if (result)
        return result;
    node_build(&f->conn->batch);
    node_build_read(&f->conn->batch, f->fid, offset, size < NODE_MAX_IO ? size : NODE_MAX_IO,
                    flags);
    const struct node_batch_reply *reply;
    result = file_send(f, &reply, flags);
    if (result)
        return result;
    const struct wire_bytes *data = &reply->results.data[0].read->data;
    if (data->count > size)
        return NODE_ERROR_IO;
    if (data->count)
        memcpy(buffer, data->data, data->count);
    *got = (uint32_t)data->count;
    return 0;
}

int32_t ns_write(struct ns_file *f, uint64_t offset, const void *data, uint32_t size,
                 uint32_t flags, uint32_t *written)
{
    *written = 0;
    int32_t result = file_ready(f);
    if (result)
        return result;
    uint32_t sent = size < NODE_MAX_IO ? size : NODE_MAX_IO;
    node_build(&f->conn->batch);
    node_build_write(&f->conn->batch, f->fid, offset, data, sent, flags);
    const struct node_batch_reply *reply;
    result = file_send(f, &reply, flags);
    if (result)
        return result;
    // A caller steps through its buffer by this.
    if (reply->results.data[0].write->count > sent)
        return NODE_ERROR_IO;
    *written = reply->results.data[0].write->count;
    return 0;
}

void ns_close(struct ns_file *f)
{
    if (!f)
        return;
    if (f->conn) {
        ns_clunk(f->hub, f->conn, f->fid, f->instance);
        ns_conn_put(f->hub, f->conn);
    }
    ns_hub_put(f->hub);
    vx_free(f);
}

int32_t ns_file_session(struct ns_file *f, struct wire_client **client, uint32_t *fid)
{
    int32_t result = file_ready(f);
    if (result)
        return result;
    *client = &f->conn->client.wire;
    *fid = f->fid;
    return 0;
}

char *ns_path_under(struct ns *ns, const char *path, const struct conn *c)
{
    char at[NS_PATH_MAX], under_root[NS_PATH_MAX];
    if (!clean(ns->cwd, path, at))
        return nullptr;
    const char *rest = "";
    const struct mount *m = resolve(ns, at, &rest);
    for (uint32_t i = 0; m && i < m->count; i++) {
        if (m->member[i].conn == c && join(m->member[i].subpath, rest, under_root))
            return duplicate(under_root);
    }
    return nullptr;
}

// ---- whole files ----

static int32_t read_all(struct ns_file *f, uint8_t *buffer, size_t size, size_t *got)
{
    for (*got = 0;;) {
        uint8_t more;
        bool full = *got == size;
        uint32_t n;
        int32_t result = ns_read(f, *got, full ? &more : buffer + *got,
                                 full                        ? 1
                                 : size - *got < NODE_MAX_IO ? (uint32_t)(size - *got)
                                                             : NODE_MAX_IO,
                                 NODE_IO_FLAGS_PURE, &n);
        if (result)
            return result;
        if (!n)
            return 0;
        if (full)
            return NODE_ERROR_NO_SPACE;
        *got += n;
    }
}

int32_t ns_read_file(struct ns *ns, const char *path, void *buffer, size_t size, size_t *got)
{
    *got = 0;
    int32_t result = 0;
    // Pure reads only, so a server that restarts costs a second go.
    for (unsigned attempt = 0; attempt < 3; attempt++) {
        struct ns_file *f;
        result = ns_open(ns, path, &f);
        if (result)
            return result;
        result = read_all(f, buffer, size, got);
        ns_close(f);
        if (result != NODE_ERROR_STALE)
            break;
    }
    return result;
}

int32_t ns_write_file(struct ns *ns, const char *path, const void *data, size_t size)
{
    struct ns_file *f;
    int32_t result = ns_open(ns, path, &f);
    if (result)
        return result;
    size_t done = 0;
    do {
        size_t left = size - done;
        uint32_t n = 0;
        result = ns_write(f, done, (const uint8_t *)data + done,
                          left < NODE_MAX_IO ? (uint32_t)left : NODE_MAX_IO, 0, &n);
        done += n;
        if (!result && !n && left)
            result = NODE_ERROR_IO;
    } while (!result && done < size);
    ns_close(f);
    return result;
}

int32_t ns_post(struct ns *ns, const char *dir, const char *name, struct handle object,
                struct handle page, struct handle signal)
{
    struct wire_handles handles = {};
    struct node_post_request request = {.name = {strlen(name), name},
                                        .object = wire_put(&handles, object),
                                        .page = wire_put(&handles, page),
                                        .signal = wire_put(&handles, signal)};
    struct ns_file *f;
    int32_t result = ns_open(ns, dir, &f);
    if (!result && !f->conn)
        result = NODE_ERROR_UNSUPPORTED;
    if (!result)
        result = file_ready(f);
    if (!result) {
        struct conn *c = f->conn;
        request.fid = f->fid;
        wire_message_release(&c->reply);
        result = file_failed(
            f, node_post(&c->client.wire, &request, &handles, &c->reply, ns_deadline(f->hub)));
    }
    wire_handles_close(&handles);
    ns_close(f);
    return result;
}

int32_t ns_memory(struct ns *ns, const char *path, bool executable, struct handle *memory,
                  uint64_t *size)
{
    *memory = (struct handle){};
    int32_t result = 0;
    for (unsigned attempt = 0; attempt < 3; attempt++) {
        struct ns_file *f;
        result = ns_open(ns, path, &f);
        if (result)
            return result;
        result = file_ready(f);
        if (!result) {
            struct conn *c = f->conn;
            const struct node_memory_reply *reply;
            wire_message_release(&c->reply);
            result =
                node_memory(&c->client.wire,
                            &(struct node_memory_request){.fid = f->fid, .executable = executable},
                            &c->reply, &reply, ns_deadline(ns->hub));
            if (!result) {
                *memory = wire_take(&c->reply.handles, reply->memory);
                *size = reply->size;
            } else {
                result = file_failed(f, result);
            }
        }
        ns_close(f);
        if (result != NODE_ERROR_STALE)
            break;
    }
    return result;
}
