// SPDX-License-Identifier: BSD-2-Clause
// Endpoints, badges, calls and kernel notices (M02-1 §2 to §4).
#pragma once
#include <kbase/callstate.h>
#include <kbase/sched.h>

#define RECV_SCAN 64   // queued calls one recv looks at
#define RECV_REMOVES 8 // of which it may end, a step
#define ENDPOINT_STEP 32

// ---- notices (M02-1 §4.4) ----

// A node inside an object that already exists: posting it allocates nothing.
struct notice {
    struct list_node node; // on an endpoint, under its lock
    bool linked;
    uint8_t tag, words; // enum vx_tag
    uint64_t cookie, word[3];
    // Delivered or thrown away: gives back what the link held. No lock held.
    void (*release)(struct notice *n);
};

struct endpoint {
    struct object object;
    struct lock lock;         // rank 50
    bool closed;              // being destructed: nothing more links
    struct list_node notices; // of struct notice, ahead of calls
    struct list_node calls;   // of struct ipc_call.queued, in arrival order
    struct list_node receivers;
    struct watchers watchers;
    _Atomic uint32_t repliers; // entries and staged handles with REPLY
};

struct badge {
    struct object object;
    struct weak endpoint;
    uint64_t cookie;
    bool gone;                // under the endpoint's lock
    _Atomic bool revoked;     // the one end has been claimed
    _Atomic uint32_t callers; // entries and staged handles with CALL
    struct notice notice;     // badge gone
};

// A handle travelling in a message: a ref, and the count its rights have.
struct staged {
    struct object *object;
    struct object *from; // a domain's: whose MANAGE is carried
    uint32_t rights;
    uint16_t kind; // the entry's
};

struct ipc_call;

// For a call the kernel makes.
struct ipc_kernel_ops {
    // Whether the reply is a verdict this call takes; VX_INVALID keeps the token.
    uint32_t (*verdict)(const struct vx_msg *reply);
    // Once, when the call is DONE, after every lock is released. `reply` is
    // meaningful when status is VX_OK.
    void (*done)(struct ipc_call *c, uint32_t status, const struct vx_msg *reply);
    // A call with a waiter, once, under the call's lock, after the waiter's wait
    // was claimed and before it is woken: s.status and, if VX_OK, msg say what
    // ended it. Takes no lock of rank 55 or below.
    void (*wake)(struct ipc_call *c, struct thread *waiter);
};

struct ipc_call {
    struct object object; // kind PENDING; the token entry is of entry kind REPLY
    struct lock lock;     // rank 55
    struct callstate s;
    struct weak endpoint, badge; // badge: kind 0 for a direct call
    uint64_t cookie;
    uint64_t deadline;
    struct timer timer;    // holds a ref while in a heap
    uint8_t priority;      // the caller's when it sent
    struct thread *waiter; // the blocked caller; read only while not DONE
    uint64_t serial;       // of the wait it armed
    struct weak holder;    // the thread that took it
    uint64_t token;
    struct list_node queued;
    struct notice notice; // call gone
    struct watchers watchers;
    const struct ipc_kernel_ops *ops; // a kernel call's
    uint64_t context[4];              // a kernel call's own
    struct vx_msg msg;                // the request until taken, then the reply
    struct staged staged[VX_MSG_HANDLES];
};

void ipc_register(void);

// With one ref.
uint32_t endpoint_new(struct account *payer, struct endpoint **out);
uint32_t badge_new(struct account *payer, struct endpoint *e, uint64_t cookie, struct badge **out);
// `destroy` on a badge. The caller has it pinned and holds no lock.
void badge_revoke(struct badge *b);

// Links a notice, unless the endpoint is closed: false, and it is the caller's
// still. No lock of rank 50 or above held.
bool endpoint_post(struct endpoint *e, struct notice *n);

// A call the kernel makes with no waiter and no handle of its own. The message
// is delivered with VX_RECEIVED_KERNEL; `give`, if not null, travels as its
// last word, which the message's `words` already counts. VX_OK, VX_REVOKED,
// VX_BUDGET or VX_NO_MEMORY. `context` is copied into the call.
uint32_t ipc_kernel_call(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                         struct account *payer, const struct ipc_kernel_ops *ops,
                         const uint64_t context[4], struct object *give, uint32_t give_rights);

// A kernel call whose waiter is the current thread (a fault call): WAIT_BLOCKED,
// or the statuses of ipc_kernel_call and then nothing was sent. The thread holds
// the call until it is woken or ends.
uint32_t ipc_fault_call(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                        const struct ipc_kernel_ops *ops, const uint64_t context[4],
                        struct object *give, uint32_t give_rights);

// As ipc_kernel_call with nothing given, and *held gets a ref on the call, with
// which it can be taken back.
uint32_t ipc_kernel_request(struct endpoint *e, uint64_t cookie, const struct vx_msg *msg,
                            struct account *payer, const struct ipc_kernel_ops *ops,
                            const uint64_t context[4], struct ipc_call **held);
// Ends a kernel call that is no longer wanted: queued, it goes unseen; taken,
// its server is told call gone. With `queued_only` a taken one is left to be
// answered. No lock held.
void ipc_kernel_withdraw(struct ipc_call *c, bool queued_only);

// ---- the operations, for the current thread ----

// `to` is a pinned endpoint or badge. Blocks: the caller has set thread->op.
uint32_t ipc_send_wait(struct object *to, uint64_t msg_va, uint64_t out_va, uint64_t deadline,
                       uint64_t leeway);
uint32_t ipc_call_start(struct object *to, uint64_t msg_va, uint64_t deadline, uint64_t *pending);
// The woken caller of ipc_send_wait, on re-entry.
uint32_t ipc_collect(struct thread *t);
uint32_t ipc_call_result(struct ipc_call *c, uint64_t out_va);
void ipc_call_cancel(struct ipc_call *c);
// Checks a receive's output buffer, filling its pages.
uint32_t ipc_recv_buffer(uint64_t out_va);
// VX_OK, a status, WAIT_BLOCKED or WAIT_RESTART. Blocks: thread->op is set.
uint32_t ipc_recv(struct endpoint *e, uint64_t out_va, uint64_t deadline, uint64_t leeway);
uint32_t ipc_reply(struct ipc_call *c, uint64_t token, uint64_t msg_va, bool then_recv);
// What thread->op held of IPC: a sync call is abandoned, a receive's duty
// passes on.
void ipc_release_op(struct thread *t);
