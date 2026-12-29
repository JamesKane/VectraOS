// SPDX-License-Identifier: BSD-2-Clause
// Between the files of the namespace library.
#pragma once
#include <node/client.h>
#include <ns/ns.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <session/session.h>
#include <urt/runtime.h>

#define NS_FIDS 4096
// The names one walk operation carries, and one batch.
#define WALK_NAMES NODE_MAX_NAMES

// A capability and the session on it. A session that ends takes its fids with
// it: instance counts them.
struct conn {
    uint32_t refs; // members and files that hold it
    struct handle service;
    bool watched; // its signal is in the set
    uint32_t instance;
    uint64_t fids[NS_FIDS / 64]; // in use; 0 is the root
    struct session_client client;
    struct wire_message reply;
    uint8_t reply_data[WIRE_MAX] __attribute__((aligned(8)));
    struct node_builder batch;
};

struct ns_watch {
    struct ns_hub *hub;
    struct conn *conn; // null: a free entry
    char *path;        // under the capability's root
    uint32_t fid, instance;
    bool lost, over;
    ns_watch_fn *changed;
    void *ctx;
};

// What a namespace and its clones share.
struct ns_hub {
    uint32_t refs; // namespaces, files and watches
    struct handle self, set;
    uint32_t namespaces, rings; // tables, and bulk rings not yet closed
    uint64_t timeout;
    struct conn *conn[NS_CONNS_MAX];
    struct ns_watch watch[NS_WATCHES_MAX];
    unsigned delivered;
};

struct member {
    struct conn *conn;
    char *subpath; // without a leading or trailing '/'
    uint32_t flags;
};

struct mount {
    char *path; // clean
    uint32_t count;
    struct member member[NS_UNION_MAX];
};

struct ns {
    struct ns_hub *hub;
    bool sealed;
    uint32_t mounts;
    struct mount mount[NS_MOUNTS_MAX];
    char cwd[NS_PATH_MAX];
};

struct ns_file {
    struct ns_hub *hub;
    struct conn *conn; // null: a directory the namespace makes up
    uint32_t fid, instance;
};

// ---- conn.c ----

uint64_t ns_now(void);
uint64_t ns_deadline(const struct ns_hub *hub);
struct conn *ns_conn_new(struct ns_hub *hub, struct handle service); // consumes it
void ns_conn_put(struct ns_hub *hub, struct conn *c);
void ns_hub_put(struct ns_hub *hub);
// Forgets the session: its fids are gone and its watches are to be made again.
void ns_conn_reset(struct ns_hub *hub, struct conn *c);
// Attaches if need be, resetting first a session the server has ended.
enum vx_status ns_conn_ready(struct ns_hub *hub, struct conn *c);
uint32_t ns_fid_new(struct conn *c); // 0: none left
void ns_fid_free(struct conn *c, uint32_t fid);
// Lets a fid go, on the server too, if its session is still the one.
void ns_clunk(struct ns_hub *hub, struct conn *c, uint32_t fid, uint32_t instance);
// Adds the walk of path from fid 0 to `to`, several operations for a long one.
// Returns how many, or 0 if it has too many names.
uint32_t ns_build_walk(struct node_builder *b, uint32_t to, const char *path);
// What a call's failure means for the session (§5.1): true to build the batch
// again and send it once more.
bool ns_retry(struct ns_hub *hub, struct conn *c, int32_t *result, bool safe, unsigned attempt);
// Sends c->batch. 0 with *reply, which may carry a failure; or a status
// negated.
int32_t ns_send(struct ns_hub *hub, struct conn *c, const struct node_batch_reply **reply,
                uint64_t deadline);

// ---- ns.c ----

// The path under the root of the member on `c` that holds path: the caller's to
// free. null: no memory, or no such member.
char *ns_path_under(struct ns *ns, const char *path, const struct conn *c);
