// SPDX-License-Identifier: BSD-2-Clause
// Between the files of gate (M05-1 §5). One thread with a dispatcher, and no
// call of it blocks: each is a Node batch started on a session of gate's own
// (link.c) and finished when the reply is there. conn.c is the connections.
#pragma once
#include <authik/authik.h>
#include <gateconn/gateconn.h>
#include <gatepolicy/gatepolicy.h>
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define MS (GC_SECOND / 1000)
#define CALL_WAIT (5 * GC_SECOND) // the deadline of a call that should not wait

// ---- link.c: the sessions and the calls on them ----

// After LINKS come the trees gate exports (export.c).
enum link_name { LINK_NET, LINK_FACTOTUM, LINK_LOG, LINK_LAUNCHER, LINK_NODE, LINK_ESP, LINKS };
#define EXPORTS 4

struct link {
    const char *mount;
    struct session_client client;
    struct handle badge;
    bool up, broken;
    uint32_t instance; // goes up when the session is given up
    uint64_t fids[4];  // in use; fid 0 is the root
};

struct rpc;
typedef void rpc_done(struct rpc *r, int32_t result, const struct node_batch_reply *reply);

// One call in flight.
struct rpc {
    struct link *link;
    struct wire_call call;
    int source;
    bool busy;
    uint32_t ops;
    rpc_done *done;
    void *ctx;
};

extern struct link links[LINKS + EXPORTS];

// The batch the next rpc_send sends.
struct node_builder *rpc_build(void);
// False: it could not be started, and done is not called. deadline 0: none.
bool rpc_send(struct rpc *r, enum link_name link, uint64_t deadline, rpc_done *done, void *ctx);
// Ends a call in flight, whose done is then not called.
void rpc_cancel(struct rpc *r);

uint32_t fid_new(struct link *l); // 0: none
// Clunks it when a call can be spared for that, then frees the number.
void fid_clunk(struct link *l, uint32_t fid);
void clunk_kick(void);

bool link_attach(struct link *l, struct ns *ns); // waits; not in a handler
void link_drop(struct link *l);

// The bytes a read's result i holds.
static inline const uint8_t *read_result(const struct node_batch_reply *reply, unsigned i,
                                         size_t *n)
{
    const struct wire_bytes *data = &reply->results.data[i].read->data;
    *n = data->count;
    return data->data;
}

// ---- main.c ----

struct gate {
    struct dispatcher loop;
    struct nodetree *tree;
    struct nodeserve serve;
    struct ns *ns;

    struct gw_trust trust;
    struct gp_refusals refusals;
    const char *refused_for; // the last refusal's why
    bool alone;              // an operation of which one runs at a time

    bool have_key, listening, healthy;
    char net_status[768];
    char services[3072];
};

extern struct gate gate;

uint64_t gate_now(void);

// ---- conn.c ----

void listener_start(void); // announces, then takes calls
bool listener_idle(void);
void listener_drop(void);  // the session with net is gone
void conns_drop_all(void); // with their calls
void conns_tick(uint64_t now);
uint64_t conns_deadline(void);
// Closes the connections of a key, but for `keep`.
struct conn;
void conns_close_key(const uint8_t key[NOISE_KEY], const struct conn *keep);
unsigned conns_count(void);
