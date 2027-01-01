// SPDX-License-Identifier: BSD-2-Clause
// The nodes: what a service declares, the changes clients and services make,
// and teardown, which never recurses: clients build the depth.
#include "internal.h"

void *node_alloc(struct nodetree *t, size_t size)
{
    return t->config.heap.alloc(t->config.heap.ctx, size ? size : 1);
}

void node_free(struct nodetree *t, void *p)
{
    if (p)
        t->config.heap.free(t->config.heap.ctx, p);
}

// A name is 1 to 255 bytes without '/' or NUL, and not "." or ".." (§4.3). That
// it is UTF-8 the wire has checked.
bool node_name_ok(const char *name, size_t n)
{
    if (!n || n > NODE_MAX_NAME)
        return false;
    if (name[0] == '.' && (n == 1 || (n == 2 && name[1] == '.')))
        return false;
    for (size_t i = 0; i < n; i++) {
        if (name[i] == '/' || !name[i])
            return false;
    }
    return true;
}

int64_t node_now(const struct nodetree *t)
{
    return t->config.now ? t->config.now(t->config.ctx) : 0;
}

bool node_is_dir(const struct treenode *n)
{
    return n->type == TYPE_DIR || n->type == TYPE_MOUNT;
}

struct treenode *node_child(const struct treenode *dir, const char *name, size_t n)
{
    for (uint32_t i = 0; i < dir->count; i++) {
        struct treenode *c = dir->child[i];
        if (c->name_size == n && !memcmp(c->name, name, n))
            return c;
    }
    return nullptr;
}

uint32_t node_after(const struct treenode *dir, uint64_t path)
{
    uint32_t low = 0, high = dir->count;
    while (low < high) {
        uint32_t mid = low + (high - low) / 2;
        if (dir->child[mid]->path <= path)
            low = mid + 1;
        else
            high = mid;
    }
    return low;
}

// Room for one more element of `size` bytes.
static bool grow(struct nodetree *t, void **array, uint32_t *capacity, uint32_t count, size_t size)
{
    if (count < *capacity)
        return true;
    uint32_t more = *capacity ? *capacity * 2 : 4;
    void *p = node_alloc(t, more * size);
    if (!p)
        return false;
    if (count)
        memcpy(p, *array, count * size);
    node_free(t, *array);
    *array = p;
    *capacity = more;
    return true;
}

static bool reserve_child(struct treenode *dir)
{
    return grow(dir->tree, (void **)&dir->child, &dir->capacity, dir->count, sizeof *dir->child);
}

static void insert(struct treenode *dir, struct treenode *n)
{
    uint32_t at = node_after(dir, n->path);
    memmove(dir->child + at + 1, dir->child + at, (dir->count - at) * sizeof *dir->child);
    dir->child[at] = n;
    dir->count++;
    n->parent = dir;
}

static void unlink_child(struct treenode *n)
{
    struct treenode *dir = n->parent;
    uint32_t at = node_after(dir, n->path) - 1;
    memmove(dir->child + at, dir->child + at + 1, (dir->count - at - 1) * sizeof *dir->child);
    dir->count--;
    n->parent = nullptr;
}

static char *copy_name(struct nodetree *t, const char *name, size_t n)
{
    char *p = node_alloc(t, n + 1);
    if (p && n)
        memcpy(p, name, n);
    return p;
}

// Watchers and the version of a directory whose entries changed.
static void entries_changed(struct treenode *dir, uint64_t seq, enum node_change_kind kind,
                            const char *name, size_t size)
{
    dir->version++;
    dir->mtime = node_now(dir->tree);
    node_notify(dir, seq, kind, name, size);
}

struct treenode *node_new(struct treenode *parent, const char *name, size_t n, enum node_type type)
{
    if (!parent || parent->detached || !node_is_dir(parent) || parent->type == TYPE_MOUNT ||
        !node_name_ok(name, n) || node_child(parent, name, n) || !reserve_child(parent))
        return nullptr;
    struct nodetree *t = parent->tree;
    struct treenode *node = node_alloc(t, sizeof *node);
    if (!node)
        return nullptr;
    node->name = copy_name(t, name, n);
    if (!node->name) {
        node_free(t, node);
        return nullptr;
    }
    node->tree = t;
    node->name_size = (uint32_t)n;
    node->path = ++t->next_path;
    node->type = type;
    node->mask = ALL_RIGHTS;
    node->mtime = node_now(t);
    node->source = &node->own;
    insert(parent, node);
    entries_changed(parent, ++t->seq, NODE_CHANGE_KIND_CREATED, node->name, node->name_size);
    return node;
}

static void free_attributes(struct treenode *n)
{
    for (uint32_t i = 0; i < n->attributes; i++)
        node_free(n->tree, n->attribute[i].name);
    node_free(n->tree, n->attribute);
    n->attribute = nullptr;
    n->attributes = n->attribute_capacity = 0;
    n->attribute_bytes = 0;
}

static void unqueue(struct nodetree *t, struct nodetree_source *source)
{
    if (!source->queued)
        return;
    struct nodetree_source **at = &t->ready_first, *before = nullptr;
    while (*at != source) {
        before = *at;
        at = &(*at)->next;
    }
    *at = source->next;
    if (t->ready_last == source)
        t->ready_last = before;
    source->queued = false;
}

static void destroy(struct treenode *n)
{
    struct nodetree *t = n->tree;
    if (n->release)
        n->release(n->release_ctx);
    unqueue(t, &n->own);
    node_log_free(n);
    free_attributes(n); // the root's: a removed node's have gone
    node_free(t, n->child);
    node_free(t, n->name);
    node_free(t, n);
}

void node_detach(struct treenode *n)
{
    if (n->poster) {
        struct treenode **at = &n->poster->posted;
        while (*at != n)
            at = &(*at)->next_posted;
        *at = n->next_posted;
        n->poster = nullptr;
    }
    struct nodetree *t = n->tree;
    struct treenode *dir = n->parent;
    uint64_t seq = ++t->seq;
    unlink_child(n);
    node_notify(n, seq, NODE_CHANGE_KIND_REMOVED, "", 0);
    entries_changed(dir, seq, NODE_CHANGE_KIND_REMOVED, n->name, n->name_size);
    // What a removed node held goes now: fids that still name it get nothing.
    if (n->type == TYPE_BYTES) {
        node_free(t, n->bytes.data);
        n->bytes.data = nullptr;
        n->bytes.size = n->bytes.capacity = 0;
    }
    free_attributes(n);
    if (n->owned)
        n->area->nodes--;
    if (n->area_root)
        node_free(t, n->area);
    n->area = nullptr;
    n->detached = true;
    if (n->source->head)
        nodetree_ready(t, n->source);
    if (!n->refs)
        destroy(n);
}

void node_unref(struct treenode *n)
{
    if (!--n->refs && n->detached)
        destroy(n);
}

// Leaves first, going back up by the parent pointers: no stack, whatever the
// depth.
static void remove_tree(struct treenode *top, bool itself)
{
    struct treenode *n = top;
    for (;;) {
        while (n->count)
            n = n->child[n->count - 1];
        if (n == top)
            break;
        struct treenode *up = n->parent;
        node_detach(n);
        n = up;
    }
    if (itself)
        node_detach(top);
}

void nodetree_remove(struct treenode *n)
{
    struct nodetree *t = n->tree;
    if (n->detached)
        return;
    node_busy(t);
    remove_tree(n, n != t->root);
    node_idle(t);
}

static void mark(struct treenode *top)
{
    // Down and across by the parent pointers, as remove_tree: no stack.
    struct treenode *n = top;
    top->disconnected = true;
    for (;;) {
        if (n->count) {
            n = n->child[0];
        } else {
            uint32_t at = 0;
            for (; n != top; n = n->parent) {
                struct treenode *up = n->parent;
                for (at = 0; up->child[at] != n; at++)
                    ;
                if (at + 1 < up->count) {
                    n = up->child[at + 1];
                    break;
                }
            }
            if (n == top)
                return;
        }
        n->disconnected = true;
    }
}

void nodetree_disconnect(struct treenode *n)
{
    if (n->detached)
        return;
    mark(n);
    nodetree_remove(n);
}

uint64_t nodetree_stamp(const struct nodetree *t)
{
    return t->stamp;
}

void nodetree_set_mtime(struct treenode *n, int64_t mtime)
{
    n->mtime = mtime;
}

void node_modified(struct treenode *n)
{
    uint64_t seq = ++n->tree->seq;
    n->version++;
    n->mtime = node_now(n->tree);
    node_notify(n, seq, NODE_CHANGE_KIND_MODIFIED, "", 0);
    if (n->parent)
        node_notify(n->parent, seq, NODE_CHANGE_KIND_MODIFIED, n->name, n->name_size);
}

void nodetree_changed(struct treenode *n)
{
    if (!n->detached)
        node_modified(n);
}

// ---- walking a client's subtree, at most NODETREE_DEFAULT_DEPTH deep ----

// Sets every depth below n from its own, and returns how far down it goes.
static uint32_t set_depths(struct treenode *n)
{
    struct treenode *at[NODETREE_DEFAULT_DEPTH + 1] = {n};
    uint32_t next[NODETREE_DEFAULT_DEPTH + 1] = {};
    uint32_t level = 0, height = 0;
    for (;;) {
        struct treenode *dir = at[level];
        if (next[level] < dir->count && level < NODETREE_DEFAULT_DEPTH) {
            struct treenode *c = dir->child[next[level]++];
            c->depth = dir->depth + 1;
            at[++level] = c;
            next[level] = 0;
            if (level > height)
                height = level;
        } else if (!level--) {
            return height;
        }
    }
}

enum node_error node_move(struct treenode *n, struct treenode *dir, const char *name, size_t size,
                          bool replace, bool replace_allowed)
{
    struct nodetree *t = n->tree;
    if (dir->detached)
        return NODE_ERROR_NOT_FOUND;
    if (!node_is_dir(dir))
        return NODE_ERROR_NOT_DIRECTORY;
    if (!node_name_ok(name, size))
        return NODE_ERROR_BAD_NAME;
    if (!dir->area)
        return NODE_ERROR_DENIED;
    if (dir->area != n->area)
        return NODE_ERROR_CROSS_DEVICE;
    for (struct treenode *up = dir; up; up = up->parent) {
        if (up == n)
            return NODE_ERROR_INVALID;
    }
    struct treenode *there = node_child(dir, name, size);
    if (there == n)
        return NODE_OK;
    if (there) {
        if (!replace)
            return NODE_ERROR_EXISTS;
        if (!replace_allowed || !there->owned)
            return NODE_ERROR_DENIED;
        if (node_is_dir(there) != node_is_dir(n))
            return node_is_dir(there) ? NODE_ERROR_IS_DIRECTORY : NODE_ERROR_NOT_DIRECTORY;
        if (there->count)
            return NODE_ERROR_NOT_EMPTY;
    }
    if (dir->depth + 1 + set_depths(n) > dir->area->max_depth)
        return NODE_ERROR_NO_SPACE;
    // All that can fail, before the first change.
    char *renamed = copy_name(t, name, size);
    if (!renamed || !reserve_child(dir)) {
        node_free(t, renamed);
        return NODE_ERROR_NO_SPACE;
    }
    if (there)
        node_detach(there);
    uint64_t seq = ++t->seq;
    struct treenode *from = n->parent;
    unlink_child(n);
    entries_changed(from, seq, NODE_CHANGE_KIND_REMOVED, n->name, n->name_size);
    node_free(t, n->name);
    n->name = renamed;
    n->name_size = (uint32_t)size;
    insert(dir, n);
    n->depth = dir->depth + 1;
    set_depths(n);
    entries_changed(dir, ++t->seq, NODE_CHANGE_KIND_CREATED, n->name, n->name_size);
    return NODE_OK;
}

// Makes room for a byte file of `size` bytes, without changing its size.
enum node_error node_resize_bytes(struct treenode *n, uint64_t size)
{
    if (size > n->bytes.limit)
        return NODE_ERROR_NO_SPACE;
    if (size <= n->bytes.capacity)
        return NODE_OK;
    size_t capacity = n->bytes.capacity ? n->bytes.capacity : 64;
    while (capacity < size)
        capacity *= 2;
    if (capacity > n->bytes.limit)
        capacity = n->bytes.limit;
    uint8_t *data = node_alloc(n->tree, capacity);
    if (!data)
        return NODE_ERROR_NO_SPACE;
    if (n->bytes.size)
        memcpy(data, n->bytes.data, n->bytes.size);
    node_free(n->tree, n->bytes.data);
    n->bytes.data = data;
    n->bytes.capacity = capacity;
    return NODE_OK;
}

// ---- attributes ----

struct attribute *node_find_attribute(const struct treenode *n, const char *name, size_t size)
{
    for (uint32_t i = 0; i < n->attributes; i++) {
        struct attribute *a = &n->attribute[i];
        if (a->name_size == size && !memcmp(a->name, name, size))
            return a;
    }
    return nullptr;
}

enum node_error node_put_attribute(struct treenode *n, const char *name, size_t size,
                                   const struct node_value *value, size_t limit)
{
    struct nodetree *t = n->tree;
    if (!size || size > NODE_MAX_NAME || strnlen(name, size) != size)
        return NODE_ERROR_BAD_NAME;
    struct attribute a = {.name_size = (uint32_t)size, .tag = value->tag};
    const uint8_t *data = nullptr;
    switch (value->tag) {
    case NODE_VALUE_INTEGER:
        a.integer = value->integer->value;
        break;
    case NODE_VALUE_BOOLEAN:
        a.integer = value->boolean->value;
        break;
    case NODE_VALUE_TEXT:
        data = (const uint8_t *)value->text->value.data;
        a.size = (uint32_t)value->text->value.count;
        break;
    case NODE_VALUE_DATA:
        data = value->data->value.data;
        a.size = (uint32_t)value->data->value.count;
        break;
    default:
        return NODE_ERROR_INVALID;
    }
    struct attribute *old = node_find_attribute(n, name, size);
    if (!old && n->attributes == NODE_MAX_ATTRIBUTES)
        return NODE_ERROR_NO_SPACE;
    size_t bytes = n->attribute_bytes + size + a.size;
    if (old)
        bytes -= (size_t)old->name_size + old->size;
    if (bytes > limit)
        return NODE_ERROR_NO_SPACE;
    if (!old && !grow(t, (void **)&n->attribute, &n->attribute_capacity, n->attributes,
                      sizeof *n->attribute))
        return NODE_ERROR_NO_SPACE;
    a.name = node_alloc(t, size + a.size);
    if (!a.name)
        return NODE_ERROR_NO_SPACE;
    memcpy(a.name, name, size);
    if (a.size)
        memcpy(a.name + size, data, a.size);
    a.data = (const uint8_t *)a.name + size;
    if (old) {
        node_free(t, old->name);
        *old = a;
    } else {
        n->attribute[n->attributes++] = a;
    }
    n->attribute_bytes = bytes;
    return NODE_OK;
}

enum node_error node_drop_attribute(struct treenode *n, const char *name, size_t size)
{
    struct attribute *a = node_find_attribute(n, name, size);
    if (!a)
        return NODE_ERROR_NOT_FOUND;
    n->attribute_bytes -= (size_t)a->name_size + a->size;
    node_free(n->tree, a->name);
    memmove(a, a + 1, (size_t)(n->attribute + --n->attributes - a) * sizeof *a);
    return NODE_OK;
}

enum node_error nodetree_set_attribute(struct treenode *n, const char *name,
                                       const struct node_value *value)
{
    if (n->detached)
        return NODE_ERROR_NOT_FOUND;
    enum node_error e = node_put_attribute(n, name, strlen(name), value, SIZE_MAX);
    if (e == NODE_OK)
        node_modified(n);
    return e;
}

// ---- declaring ----

static struct treenode *add(struct treenode *parent, const char *name, enum node_type type,
                            void *ctx)
{
    if (!parent || parent->detached)
        return nullptr;
    node_busy(parent->tree);
    struct treenode *n = node_new(parent, name, strlen(name), type);
    if (n)
        n->ctx = ctx;
    node_idle(parent->tree);
    return n;
}

struct treenode *nodetree_add_dir(struct treenode *parent, const char *name)
{
    return add(parent, name, TYPE_DIR, nullptr);
}

struct treenode *nodetree_add_refresh_dir(struct treenode *parent, const char *name,
                                          void (*refresh)(void *ctx, struct treenode *dir),
                                          void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_DIR, ctx);
    if (n)
        n->refresh = refresh;
    return n;
}

struct treenode *nodetree_add_lazy_dir(struct treenode *parent, const char *name,
                                       nodetree_fill_fn *fill, void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_DIR, ctx);
    if (n)
        n->fill = fill;
    return n;
}

struct treenode *nodetree_add_client_dir(struct treenode *parent, const char *name,
                                         const struct nodetree_limits *limits)
{
    if (!parent || parent->detached)
        return nullptr;
    struct area *area = node_alloc(parent->tree, sizeof *area);
    struct treenode *n = area ? add(parent, name, TYPE_DIR, nullptr) : nullptr;
    if (!n) {
        node_free(parent->tree, area);
        return nullptr;
    }
    struct nodetree_limits l = limits ? *limits : (struct nodetree_limits){};
    *area = (struct area){
        .max_nodes = l.max_nodes ? l.max_nodes : NODETREE_DEFAULT_NODES,
        .max_depth = l.max_depth && l.max_depth < NODETREE_DEFAULT_DEPTH ? l.max_depth
                                                                         : NODETREE_DEFAULT_DEPTH,
        .max_file = l.max_file ? l.max_file : NODETREE_DEFAULT_FILE,
    };
    n->area = area;
    n->area_root = true;
    return n;
}

struct treenode *nodetree_add_bytes(struct treenode *parent, const char *name, const void *data,
                                    size_t size, size_t capacity)
{
    struct treenode *n = add(parent, name, TYPE_BYTES, nullptr);
    if (!n)
        return nullptr;
    n->bytes.limit = capacity > size || !capacity ? capacity : size;
    if (size) {
        n->bytes.data = node_alloc(n->tree, size);
        if (!n->bytes.data) {
            nodetree_remove(n);
            return nullptr;
        }
        memcpy(n->bytes.data, data, size);
        n->bytes.size = n->bytes.capacity = size;
    }
    return n;
}

struct treenode *nodetree_add_text(struct treenode *parent, const char *name,
                                   nodetree_render_fn *render, nodetree_command_fn *command,
                                   void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_TEXT, ctx);
    if (n) {
        n->text.render = render;
        n->text.command = command;
    }
    return n;
}

struct treenode *nodetree_add_memory(struct treenode *parent, const char *name,
                                     const struct nodetree_memory *memory)
{
    struct treenode *n = add(parent, name, TYPE_MEMORY, nullptr);
    if (n)
        n->memory = *memory;
    return n;
}

struct treenode *nodetree_add_file(struct treenode *parent, const char *name,
                                   const struct nodetree_file_ops *ops, void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_FILE, ctx);
    if (n)
        n->ops = ops;
    return n;
}

struct treenode *nodetree_add_service(struct treenode *parent, const char *name,
                                      nodetree_connect_fn *connect, void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_SERVICE, ctx);
    if (n)
        n->connect = connect;
    return n;
}

struct treenode *nodetree_add_mount(struct treenode *parent, const char *name,
                                    nodetree_connect_fn *connect, void *ctx)
{
    struct treenode *n = add(parent, name, TYPE_MOUNT, ctx);
    if (n)
        n->connect = connect;
    return n;
}

void nodetree_set_rights(struct treenode *n, uint32_t rights)
{
    n->mask = rights;
}

void nodetree_on_free(struct treenode *n, void (*release)(void *ctx), void *ctx)
{
    n->release = release;
    n->release_ctx = ctx;
}

struct treenode *nodetree_at(struct nodetree *t, const char *path)
{
    struct treenode *n = t->root;
    while (n && *path) {
        if (*path == '/') {
            path++;
            continue;
        }
        size_t length = 0;
        while (path[length] && path[length] != '/')
            length++;
        n = node_child(n, path, length);
        path += length;
    }
    return n;
}

void nodetree_set_source(struct treenode *file, struct nodetree_source *source)
{
    file->source = source;
}

void nodetree_ready_node(struct treenode *file)
{
    nodetree_ready(file->tree, file->source);
}

// ---- the tree ----

struct nodetree *nodetree_new(const struct nodetree_config *config)
{
    struct nodetree *t = config->heap.alloc(config->heap.ctx, sizeof *t);
    if (!t)
        return nullptr;
    t->config = *config;
    t->next_path = 1;
    t->seq = 1; // a watch's `since` of 0 is "from now"
    struct treenode *root = node_alloc(t, sizeof *root);
    char *name = copy_name(t, "", 0);
    if (!root || !name) {
        node_free(t, root);
        node_free(t, name);
        node_free(t, t);
        return nullptr;
    }
    *root = (struct treenode){.tree = t, .name = name, .path = 1, .mask = ALL_RIGHTS};
    root->mtime = node_now(t);
    root->source = &root->own;
    t->root = root;
    return t;
}

struct treenode *nodetree_root(struct nodetree *t)
{
    return t->root;
}

void nodetree_free(struct nodetree *t)
{
    while (t->sessions)
        nodetree_session_end(t->sessions);
    nodetree_remove(t->root);
    destroy(t->root);
    node_free(t, t);
}

void nodetree_set_post(struct treenode *dir, nodetree_post_fn *post, void *ctx)
{
    dir->post = post;
    dir->post_ctx = ctx;
}
