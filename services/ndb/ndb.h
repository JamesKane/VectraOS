// SPDX-License-Identifier: BSD-2-Clause
// Between the files of ndb (services §3.2): link.c is its session with net and
// the calls on it, none of which waits; main.c the requests.
#pragma once
#include <node/client.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define SECOND UINT64_C(1000000000)
#define CALL_WAIT (5 * SECOND)

struct rpc;
typedef void rpc_done(struct rpc *r, int32_t result, const struct node_batch_reply *reply);

// One call in flight.
struct rpc {
    struct wire_call call;
    int source;
    bool busy;
    uint32_t ops;
    rpc_done *done;
    void *ctx;
    struct dispatch_timer timer; // its deadline
};

extern struct dispatcher loop;

uint64_t ndb_now(void);
bool link_attach(struct ns *ns); // waits; not in a handler
bool link_up(void);
// The session is lost: to be dropped and made again, outside a handler.
bool link_broken(void);
void link_drop(void);
// The batch the next rpc_send sends.
struct node_builder *rpc_build(void);
// False: it could not be started, and done is not called. When the deadline
// passes, done is called with a status; deadline 0 is none.
bool rpc_send(struct rpc *r, uint64_t deadline, rpc_done *done, void *ctx);
void rpc_cancel(struct rpc *r); // done is then not called
uint32_t fid_new(void);         // 0: none
void fid_clunk(uint32_t fid);   // when a call can be spared for it
// The bytes the read at result i holds.
static inline const uint8_t *read_result(const struct node_batch_reply *reply, unsigned i,
                                         size_t *n)
{
    const struct wire_bytes *data = &reply->results.data[i].read->data;
    *n = data->count;
    return data->data;
}
