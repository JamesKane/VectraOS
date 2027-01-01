// SPDX-License-Identifier: BSD-2-Clause
// Between the files of NodeTree.
#pragma once
#include <node/tree.h>
#include <rt/format.h>
#include <rt/string.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

#define ALL_RIGHTS 0x3fu

enum node_type : uint8_t {
    TYPE_DIR, // plain, refreshed or client-creatable
    TYPE_BYTES,
    TYPE_TEXT,
    TYPE_MEMORY,
    TYPE_FILE,
    TYPE_SERVICE,
    TYPE_MOUNT,
};

// The bounds of one client-creatable directory, and what is under it.
struct area {
    uint32_t nodes, max_nodes, max_depth, max_file;
};

struct attribute {
    char *name; // the value's bytes follow it, in one block
    uint32_t name_size;
    uint64_t tag; // enum node_value_tag
    int64_t integer;
    const uint8_t *data;
    uint32_t size;
};

struct change {
    uint64_t seq;
    enum node_change_kind kind;
    char *name; // null: none
    uint32_t name_size;
};

struct change_log {
    uint64_t floor; // every change after it is here
    uint32_t first, count;
    struct change entry[NODETREE_WATCH_LOG];
};

struct watch {
    struct nodetree_session *session;
    struct treenode *node;
    uint32_t fid;
    struct watch *next_of_node, *next_of_session;
    uint32_t first, count;
    struct change entry[NODETREE_EVENT_QUEUE];
};

struct treenode {
    struct nodetree *tree;
    struct treenode *parent;
    char *name;
    uint32_t name_size;
    uint64_t path;
    uint32_t version;
    int64_t mtime;
    enum node_type type;
    bool detached, owned;   // owned: a client made it
    bool disconnected;      // detached as nodetree_disconnect does
    nodetree_fill_fn *fill; // a directory fetched when used, or null
    uint32_t mask;          // rights
    uint32_t refs;          // fids and held calls
    struct area *area;      // where clients may create, or did
    bool area_root;
    uint32_t depth;          // below the area's root
    struct treenode **child; // by path
    uint32_t count, capacity;
    struct attribute *attribute;
    uint32_t attributes, attribute_capacity;
    size_t attribute_bytes;
    nodetree_post_fn *post; // a directory that takes posts
    void *post_ctx;
    struct nodetree_session *poster; // who posted this node, or null
    struct treenode *next_posted;    // of the same session
    struct watch *watches;
    struct change_log *log;
    struct nodetree_source own, *source;
    void (*release)(void *ctx);
    void *release_ctx;
    void *ctx; // of the callbacks below
    union {
        struct {
            uint8_t *data;
            size_t size, capacity, limit;
        } bytes;
        struct {
            nodetree_render_fn *render;
            nodetree_command_fn *command;
        } text;
        struct nodetree_memory memory;
        const struct nodetree_file_ops *ops;
        nodetree_connect_fn *connect;
        void (*refresh)(void *ctx, struct treenode *dir);
    };
};

struct fid {
    uint32_t id;
    uint32_t rights;
    struct treenode *node; // null: a free entry
    uint64_t generation;   // of this binding
    void *open;
    bool opened;
    struct watch *watch;
    struct nodetree_bulk *bulk; // its ring, or null
};

struct nodetree_session {
    struct nodetree *tree;
    struct nodetree_session *next;
    struct nodetree_session_config config;
    struct fid *fid;
    uint32_t fids, fid_capacity; // entries in use or once used
    struct watch *watches;
    struct treenode *posted; // nodes this session posted
    uint32_t watch_count, held;
};

struct nodetree {
    struct nodetree_config config;
    struct treenode *root;
    struct nodetree_session *sessions;
    struct nodetree_session *caller;
    struct nodetree_batch *held; // every batch that waits
    struct nodetree_source *ready_first, *ready_last;
    uint64_t next_path, seq, next_generation, next_ticket;
    uint64_t stamp; // of the calls taken
    unsigned busy;
};

// ---- tree.c ----

void *node_alloc(struct nodetree *t, size_t size);
void node_free(struct nodetree *t, void *p); // null does nothing
bool node_name_ok(const char *name, size_t n);
int64_t node_now(const struct nodetree *t);
bool node_is_dir(const struct treenode *n);
struct treenode *node_child(const struct treenode *dir, const char *name, size_t n);
// The index of the first child with a path above `path`.
uint32_t node_after(const struct treenode *dir, uint64_t path);
struct treenode *node_new(struct treenode *parent, const char *name, size_t n, enum node_type type);
void node_detach(struct treenode *n); // one without children
void node_unref(struct treenode *n);
void node_modified(struct treenode *n);
enum node_error node_move(struct treenode *n, struct treenode *dir, const char *name, size_t size,
                          bool replace, bool replace_allowed);
enum node_error node_resize_bytes(struct treenode *n, uint64_t size);
struct attribute *node_find_attribute(const struct treenode *n, const char *name, size_t size);
enum node_error node_put_attribute(struct treenode *n, const char *name, size_t size,
                                   const struct node_value *value, size_t limit);
enum node_error node_drop_attribute(struct treenode *n, const char *name, size_t size);
void node_busy(struct nodetree *t);
void node_idle(struct nodetree *t); // runs what became ready

// ---- watch.c ----

// A change at n: to its watchers and its log, under `name` (empty: itself).
void node_notify(struct treenode *n, uint64_t seq, enum node_change_kind kind, const char *name,
                 size_t size);
enum node_error node_watch(struct nodetree_session *s, struct fid *f, uint64_t since,
                           uint64_t *seq);
void node_unwatch(struct fid *f);
void node_log_free(struct treenode *n);

// ---- server.c ----

// Tries the batches that wait on a source.
void node_resume(struct nodetree_source *source);
