// SPDX-License-Identifier: BSD-2-Clause
// NodeTree, the server side of the Node protocol (system §4): an in-memory tree
// that a service publishes, and the fids, rights, batches, held calls, watches
// and capabilities of the sessions on it. One thread: the dispatcher's. Every
// function here is for that thread. A service's callbacks run inside a batch:
// they may change the tree and call nodetree_ready, but not end a session or
// free the tree.
//
// A carriage gives each attached client a session and hands its requests to
//     node_dispatch(&nodetree_ops, session, server, to, request)
// It tells the tree of CALL_GONE (nodetree_call_gone), takes events when its
// ring has room (nodetree_session_event) and ends the session when the badge
// goes (nodetree_session_end).
#pragma once
#include <node/node.h>

struct nodetree;
struct treenode;
struct nodetree_session;
struct nodetree_batch;

// What a callback returns for success. NODE_ERROR_WOULD_BLOCK from a file's
// read or write holds a call that asked to wait.
#define NODE_OK ((enum node_error)0)
// A callback's "not yet": the call is held until the node's source is ready,
// whether or not it asked to wait. For a tree whose contents are fetched.
#define NODETREE_PENDING ((enum node_error) - 2)

enum {
    NODETREE_MAX_FIDS = 4096,    // a session
    NODETREE_MAX_HELD = 64,      // calls held for one session
    NODETREE_MAX_WATCHES = 64,   // a session
    NODETREE_EVENT_QUEUE = 48,   // unsent events a watch
    NODETREE_WATCH_LOG = 64,     // changes a node keeps for replay
    NODETREE_MAX_TEXT = 1 << 20, // a rendered text file
};

// Client-creatable directories (system §4.7).
enum {
    NODETREE_DEFAULT_NODES = 4096,
    NODETREE_DEFAULT_DEPTH = 32, // also the most there can be
    NODETREE_DEFAULT_FILE = 1 << 20,
};

// alloc returns zeroed memory, 16-byte aligned, or null: vx_alloc is one.
struct nodetree_heap {
    void *(*alloc)(void *ctx, size_t size);
    void (*free)(void *ctx, void *p); // p is not null
    void *ctx;
};

// Makes the capabilities that export hands out (system §4.1, §5.1, §7.3): the
// launcher implements it, with a grant record for each badge. path is the
// node's from the tree's root ("/" is the root), good during the call; `from`
// is the grant the exporting session was made with.
//
// VX_OK: *out is the capability, which the tree now owns. VX_WOULD_BLOCK: the
// batch is held, and nodetree_mint_done(tree, ticket, ...) ends the wait. Any
// other status fails the export. It must not wait for another service.
struct nodetree_minter {
    enum vx_status (*mint)(void *ctx, uint64_t from, const char *path, uint32_t rights,
                           uint64_t ticket, struct handle *out);
    void *ctx;
};

struct nodetree_config {
    struct nodetree_heap heap;
    struct nodetree_minter minter; // mint null: files and directories do not export
    int64_t (*now)(void *ctx);     // nanoseconds, for mtime; null: 0
    // A handle to memory a client may map for reading, and running if asked.
    // Null: vx_duplicate with those rights.
    enum vx_status (*share_memory)(void *ctx, struct handle memory, bool executable,
                                   struct handle *out);
    void *ctx; // now's and share_memory's
};

struct nodetree *nodetree_new(const struct nodetree_config *config); // null: no memory
// Ends every session and frees every node.
void nodetree_free(struct nodetree *t);
struct treenode *nodetree_root(struct nodetree *t);

// ---- what a service declares ----

// Each adds a child of a directory and returns it, or null: no memory, a bad
// name, a name that is taken, or a parent that is no directory. Names are
// copied. Server nodes cannot be removed, renamed or given attributes by a
// client.

struct treenode *nodetree_add_dir(struct treenode *parent, const char *name);

// A directory brought up to date by refresh before each walk through it and
// each readdir of it. refresh adds and removes children with these functions;
// a child it leaves keeps its qid. It must not remove the directory itself.
struct treenode *nodetree_add_refresh_dir(struct treenode *parent, const char *name,
                                          void (*refresh)(void *ctx, struct treenode *dir),
                                          void *ctx);

// A directory fetched when it is used. fill is called before each walk through
// it and before each readdir that starts at its beginning. It returns NODE_OK
// when what the directory holds was asked for no earlier than `since` (the
// stamp of the call being served, see nodetree_stamp), NODETREE_PENDING to hold
// the call until nodetree_ready_node(dir), or the error the call ends with. It
// changes the children with the functions here. Such a directory takes no watch.
typedef enum node_error nodetree_fill_fn(void *ctx, struct treenode *dir, uint64_t since);
struct treenode *nodetree_add_lazy_dir(struct treenode *parent, const char *name,
                                       nodetree_fill_fn *fill, void *ctx);
// Goes up with each call taken: a fetch that begins now is fresh enough for
// every call with a stamp up to this.
uint64_t nodetree_stamp(const struct nodetree *t);
// As nodetree_remove, but fids on what is taken out answer disconnected.
void nodetree_disconnect(struct treenode *n);
// What stat gives of a node whose contents are elsewhere.
void nodetree_set_mtime(struct treenode *n, int64_t mtime);

// A directory clients may create in. 0 takes the default for a limit.
struct nodetree_limits {
    uint32_t max_nodes, max_depth, max_file;
};
struct treenode *nodetree_add_client_dir(struct treenode *parent, const char *name,
                                         const struct nodetree_limits *limits);

// A file of bytes, the first size taken from data. capacity 0: read-only, else
// the most it can grow to.
struct treenode *nodetree_add_bytes(struct treenode *parent, const char *name, const void *data,
                                    size_t size, size_t capacity);

// The text of a file, built by render on each read.
struct nodetree_text;
[[gnu::format(printf, 2, 3)]] void nodetree_printf(struct nodetree_text *out, const char *fmt, ...);
void nodetree_text_add(struct nodetree_text *out, const char *bytes, size_t n);

typedef void nodetree_render_fn(void *ctx, struct nodetree_text *out);
// One command: a write, its one trailing newline gone. Not terminated by a NUL.
typedef enum node_error nodetree_command_fn(void *ctx, const char *text, size_t n);

// render null: cannot be read (a ctl). command null: cannot be written.
struct treenode *nodetree_add_text(struct treenode *parent, const char *name,
                                   nodetree_render_fn *render, nodetree_command_fn *command,
                                   void *ctx);

// Contents in Memory that the service has mapped at data. The tree reads and
// writes through data, and hands the Memory out for `memory`. Both stay the
// service's and must last as long as the node (nodetree_on_free).
struct nodetree_memory {
    struct handle memory;
    uint8_t *data;
    uint64_t size, capacity;
    bool writable, growable; // growable: up to capacity, and writable
    bool executable;         // a client with exec may map it to run
};
struct treenode *nodetree_add_memory(struct treenode *parent, const char *name,
                                     const struct nodetree_memory *memory);

// Devices and streams: a file that is callbacks. size null: it has no length.
// open and close (both or neither) give each fid its own state, made at its
// first read or write; without them every fid sees one stream and `open` is
// null. read sets *count: 0 with NODE_OK is the end. read and write return
// NODE_ERROR_WOULD_BLOCK when there is nothing, or no room, and whoever changes
// that calls nodetree_ready. A read or write must not call it for its own file
// when it is about to return NODE_ERROR_WOULD_BLOCK.
struct nodetree_file_ops {
    uint64_t (*size)(void *ctx);
    enum node_error (*read)(void *ctx, void *open, uint64_t offset, uint8_t *buffer, uint32_t max,
                            uint32_t *count);
    enum node_error (*write)(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                             uint32_t size, uint32_t *count);
    enum node_error (*open)(void *ctx, void **open);
    void (*close)(void *ctx, void *open);
    enum node_error (*sync)(void *ctx); // null: nothing to keep
    bool pure;                          // reading has no side effect and never waits (but to fetch)
    // size is what stat says and does not bound a read; such a file takes no
    // watch. read may return NODETREE_PENDING, as write may.
    bool size_hint;
};
struct treenode *nodetree_add_file(struct treenode *parent, const char *name,
                                   const struct nodetree_file_ops *ops, void *ctx);

// Hands out a connection: to a service's own protocol (a service node), or to
// another server's tree (a mount point, a directory to stat and readdir). The
// status and ticket are as for the minter's mint.
typedef enum vx_status nodetree_connect_fn(void *ctx, uint32_t rights, uint64_t ticket,
                                           struct handle *out);
struct treenode *nodetree_add_service(struct treenode *parent, const char *name,
                                      nodetree_connect_fn *connect, void *ctx);
struct treenode *nodetree_add_mount(struct treenode *parent, const char *name,
                                    nodetree_connect_fn *connect, void *ctx);

// ---- posts (system §5.2, §7.3) ----

// What a post to a directory does. The handles are the callee's, also when it
// refuses; page and signal may be none. name is a valid name, NUL-terminated,
// good during the call. A node left in *made is the poster's: only its session
// may remove it, and it goes when that session ends.
typedef enum node_error nodetree_post_fn(void *ctx, struct nodetree_session *from, const char *name,
                                         struct handle object, struct handle page,
                                         struct handle signal, struct treenode **made);
void nodetree_set_post(struct treenode *dir, nodetree_post_fn *post, void *ctx);

// ---- changing the tree ----

// Takes a node and all below it out of the tree; the root only loses what is
// below it. Fids on them answer not_found, and held calls on them end so.
void nodetree_remove(struct treenode *n);
// Its contents changed: the version goes up and watchers hear of it.
void nodetree_changed(struct treenode *n);
// The rights a fid can have here or below: walking drops the others.
void nodetree_set_rights(struct treenode *n, uint32_t rights);
enum node_error nodetree_set_attribute(struct treenode *n, const char *name,
                                       const struct node_value *value);
// Called once when the node's memory goes: removed, and no longer named.
void nodetree_on_free(struct treenode *n, void (*release)(void *ctx), void *ctx);
// The node at a path from the root ("/a/b"), or null: for attaching a session
// to the path of a grant record.
struct treenode *nodetree_at(struct nodetree *t, const char *path);

// ---- readiness ----

// What held calls wait on (services §2.1). A file has its own; files over one
// thing share one, so that waking it cannot miss a file. It starts zeroed and
// must outlive the nodes that use it.
struct nodetree_source {
    struct nodetree_batch *head, *tail;
    struct nodetree_source *next;
    bool queued;
};
void nodetree_set_source(struct treenode *file, struct nodetree_source *source);
// Tries the held calls again: after the batch in progress, or now.
void nodetree_ready(struct nodetree *t, struct nodetree_source *source);
void nodetree_ready_node(struct treenode *file);

// ---- bulk rings (system §4.5) ----

// What a carriage that has mapped a client's ring is to the tree: it binds the
// ring to a fid and runs the entries it takes. An entry is the fid's read or
// write, with its rights; one that must wait is held, like a call with the wait
// flag, and is not counted against NODETREE_MAX_HELD (the ring bounds them).
struct nodetree_bulk {
    // An entry is done: status 0 or a node_error. It must not end the session.
    void (*done)(struct nodetree_bulk *k, uint64_t tag, int32_t status, uint32_t count);
    // The fid was clunked or rebound, or the session ended: the ring is over,
    // no entry held on it is told of, and k is the carriage's again.
    void (*gone)(struct nodetree_bulk *k);
    uint8_t *data; // the client's data area, mapped; it may change under the tree
    uint64_t data_size;
    uint8_t *scratch; // NODE_BULK_IO bytes of the service's own, shared by rings
};

struct node_sqe;

// One ring a fid. NODE_ERROR_INVALID: no such fid, or it has one; not_found,
// is_directory, unsupported (no file), denied (neither read nor write).
enum node_error nodetree_bulk_attach(struct nodetree_session *s, uint32_t fid,
                                     struct nodetree_bulk *k);
// The carriage ends a ring: gone is called, if it is still bound.
void nodetree_bulk_detach(struct nodetree_session *s, struct nodetree_bulk *k);
// Runs the entry, a private copy of the client's, on the ring's fid. done is
// called now or later.
void nodetree_bulk_submit(struct nodetree_session *s, struct nodetree_bulk *k,
                          const struct node_sqe *e);

// ---- sessions ----

// For a carriage that looks after held calls itself, and hears of cancel
// before the tree does (lib/session's session_hold and session_unhold). Without
// one the tree keeps the responder and waits for nodetree_call_gone.
struct nodetree_holder {
    size_t size; // of the carriage's record of one held call
    // Takes the call from r. record is zeroed and size bytes long.
    void (*hold)(void *ctx, void *record, struct wire_responder *r, struct nodetree_batch *batch);
    // Gives it back, to be answered now.
    struct wire_responder (*unhold)(void *ctx, void *record);
};
// The carriage has dropped a call it held: the caller cancelled or its session
// ended. The batch and its record are gone on return.
void nodetree_held_gone(struct nodetree_batch *batch);

struct nodetree_session_config {
    uint32_t rights;    // of fid 0
    uint64_t grant;     // handed to the minter
    uint32_t reply_max; // most bytes of a reply; 0: the server's buffer alone
    // There are events to take. It may be called in the middle of a batch.
    void (*events_pending)(void *ctx);
    void *ctx;
    const struct nodetree_holder *holder; // or null
    void *holder_ctx;
};

// A session whose fid 0 is root. null: no memory, or root is removed.
struct nodetree_session *nodetree_session_new(struct nodetree *t, struct treenode *root,
                                              const struct nodetree_session_config *config);
// Drops its held calls, clunks its fids, ends its watches. Before the session's
// wire_server goes.
void nodetree_session_end(struct nodetree_session *s);
// The room of the replies to batches taken from now on, for a carriage that
// learns it with each call.
void nodetree_session_set_reply_max(struct nodetree_session *s, uint32_t reply_max);
// The grant the session was made with.
uint64_t nodetree_session_grant(const struct nodetree_session *s);
// The session whose request is being run, for a callback that needs to know;
// null outside one.
struct nodetree_session *nodetree_caller(const struct nodetree *t);

// Node's methods, with a session as ctx.
extern const struct node_server_ops nodetree_ops;

// CALL_GONE named this token: lets the held call go. False if it held none.
bool nodetree_call_gone(struct nodetree *t, vx_handle token);
// A mint or a connect that answered VX_WOULD_BLOCK is done. The handle is the
// tree's from here, and is closed if the call has gone.
void nodetree_mint_done(struct nodetree *t, uint64_t ticket, enum vx_status status,
                        struct handle h);
// The session's next event, good until it is taken or the tree changes; false
// if there is none. A carriage posts it (node_events[0]) and then takes it.
bool nodetree_session_next(struct nodetree_session *s, struct node_changed_event *event);
void nodetree_session_taken(struct nodetree_session *s);
// Both, encoding into m. False if there is none, or it does not fit.
bool nodetree_session_event(struct nodetree_session *s, struct wire_message *m);
