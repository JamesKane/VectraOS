// SPDX-License-Identifier: BSD-2-Clause
// A program's namespace (system §5): paths to unions of capabilities and the
// subtrees under them, held by the client. Every service is reached through it,
// over Node; a restart of a service is dealt with here (§5.1).
//
// One namespace, its clones, their files and watches belong to one thread. Every
// call here waits for the server, so none is made from a dispatcher's handler
// (§3.4).
//
// Results are as Node's (<node/node.h>): 0, a node_error (positive), or a kernel
// status negated. A path is absolute or relative to the working directory and is
// cleaned as text, so "..", which servers never see, cannot leave a mount's
// subtree.
#pragma once
#include <node/node.h>
#include <urt/startup.h>

enum {
    NS_PATH_MAX = 1024,
    NS_UNION_MAX = 8,
    NS_MOUNTS_MAX = 64,
    NS_CONNS_MAX = 32, // capabilities in use
    NS_WATCHES_MAX = 64,
};

enum ns_place { NS_REPLACE, NS_BEFORE, NS_AFTER };
// A member's flags: it takes what is created at the mount point.
#define NS_CREATE VX_STARTUP_NS_CREATE

struct ns;
struct ns_file;
struct ns_watch;

struct ns_config {
    struct handle self;
    uint64_t timeout; // nanoseconds a call may take; 0: 30 s
};

struct ns *ns_new(const struct ns_config *config); // null: no memory
// The namespace the program was started with (§7.1): its members, working
// directory and seal. Empty if it was handed none. null: no memory.
struct ns *ns_from_startup(void);
// Ends it. Files and watches are closed first by their holders.
void ns_free(struct ns *ns);

// ---- the table ----

// Mounts a tree: a badge or endpoint, which is the namespace's from the call on
// (closed on failure), with the path under its root. Nothing is sent: the
// session is made at first use. denied if sealed.
int32_t ns_mount(struct ns *ns, struct handle service, const char *subpath, const char *path,
                 enum ns_place place, uint32_t flags);
// Adds at path what `from` names now. Allowed when sealed: it attaches nothing
// new.
int32_t ns_bind(struct ns *ns, const char *from, const char *path, enum ns_place place,
                uint32_t flags);
int32_t ns_unmount(struct ns *ns, const char *path); // not_found if none there
void ns_seal(struct ns *ns);
bool ns_sealed(const struct ns *ns);
// A copy of the table that goes its own way; the sessions are shared. No IPC.
struct ns *ns_clone(struct ns *ns);
int32_t ns_chdir(struct ns *ns, const char *path);
const char *ns_cwd(const struct ns *ns);

// What a child is started with: each member in union order. The handles and
// strings are the namespace's, good until it changes. Returns how many there
// are, writing at most max.
struct ns_member {
    struct handle service;
    const char *path, *subpath;
    uint32_t flags;
};
uint32_t ns_members(const struct ns *ns, struct ns_member *out, uint32_t max);

// ---- by path ----

struct ns_stat {
    struct node_qid qid; // path 0 for a directory the namespace makes up
    uint64_t size;
    int64_t mtime;
};
int32_t ns_stat(struct ns *ns, const char *path, struct ns_stat *out);
// Each name of the directory once: the union's members, first first, then the
// directories above the mount points below it. name is good during the call.
typedef void ns_entry_fn(void *ctx, const char *name, enum node_kind kind);
int32_t ns_list(struct ns *ns, const char *path, ns_entry_fn *entry, void *ctx);
// A whole file, by pure reads, which may be tried again. no_space if it is
// longer than size.
int32_t ns_read_file(struct ns *ns, const char *path, void *buffer, size_t size, size_t *got);
int32_t ns_write_file(struct ns *ns, const char *path, const void *data, size_t size);
// The file's contents as Memory, the caller's to close; executable only from a
// server whose files may run.
int32_t ns_memory(struct ns *ns, const char *path, bool executable, struct handle *memory,
                  uint64_t *size);
int32_t ns_remove(struct ns *ns, const char *path);
// A connection to what the node at path serves (§4.7): a service node's own
// protocol. The handle is the caller's.
int32_t ns_connect(struct ns *ns, const char *path, struct handle *out);

// Posts a capability under a name in a directory that takes posts (/srv, §5.2;
// /proc, §7.3). The handles are consumed, also on failure; page and signal may
// be none. A post stays while the session it was made on does.
int32_t ns_post(struct ns *ns, const char *dir, const char *name, struct handle object,
                struct handle page, struct handle signal);

// ---- open files ----

// A fid on the node. After the server restarts it answers stale: open again.
int32_t ns_open(struct ns *ns, const char *path, struct ns_file **out);
int32_t ns_create(struct ns *ns, const char *path, enum node_kind kind, bool exclusive,
                  struct ns_file **out);
// One read or write of at most NODE_MAX_IO. flags: enum node_io_flags; with
// wait there is no time limit.
int32_t ns_read(struct ns_file *f, uint64_t offset, void *buffer, uint32_t size, uint32_t flags,
                uint32_t *got);
int32_t ns_write(struct ns_file *f, uint64_t offset, const void *data, uint32_t size,
                 uint32_t flags, uint32_t *written);
void ns_close(struct ns_file *f);
// For what there is no call for here (a held read to cancel, a batch of the
// caller's): the session's client and the fid. stale if the server restarted.
struct wire_client;
int32_t ns_file_session(struct ns_file *f, struct wire_client **client, uint32_t *fid);

// ---- bulk rings (§4.5) ----

// A ring pair and a data area on an open file, for more than a message's worth:
// reads and writes are submitted, run at the server in its own time, and
// completed in any order. A read that has nothing yet, and a write that has no
// room, are held there until they can run.
struct ns_bulk;

struct ns_completion {
    uint64_t tag;
    int32_t status; // 0 or a node_error
    uint32_t count; // the bytes moved: a read's or a write's may be short
};

// The file is the ring's from the call on, closed on failure too. 0 entries or
// data_size takes the default: 16, and 128 KiB for each.
int32_t ns_bulk_open(struct ns_file *f, uint32_t entries, uint64_t data_size, struct ns_bulk **out);
// The data area, the caller's to share out among the entries it has in flight.
uint8_t *ns_bulk_data(struct ns_bulk *b, uint64_t *size);
// op is a node_bulk_op of <node/bulk.h>; [data, data + length) is in the data
// area. would_block: as many are in flight as the ring has entries. stale: the
// server is gone, or has ended the ring.
int32_t ns_bulk_submit(struct ns_bulk *b, uint32_t op, uint64_t tag, uint64_t offset, uint64_t data,
                       uint64_t length);
// The next completion, waiting until the deadline (0: none; a past one polls).
// VX_TIMED_OUT or VX_WOULD_BLOCK negated; stale as above.
int32_t ns_bulk_next(struct ns_bulk *b, uint64_t deadline, struct ns_completion *out);
// Waits for the writes in flight, so that none fails unheard, then ends the ring
// and closes the file. The first error of a write not yet collected, or stale.
// Reads in flight are dropped.
int32_t ns_bulk_close(struct ns_bulk *b);

// ---- watch (§4.6, §5.1) ----

// kind overflow: look again. After a restart the watch is made again and says
// overflow; if the node is no longer there it says removed and is over.
typedef void ns_watch_fn(void *ctx, enum node_change_kind kind, const char *name);
int32_t ns_watch(struct ns *ns, const char *path, ns_watch_fn *changed, void *ctx,
                 struct ns_watch **out);
void ns_unwatch(struct ns_watch *w);
// Delivers what has come for the watches of the namespace and its clones, and
// waits until the deadline for something if nothing has: VX_TIMED_OUT negated.
// A deadline in the past polls.
int32_t ns_wait(struct ns *ns, uint64_t deadline);
