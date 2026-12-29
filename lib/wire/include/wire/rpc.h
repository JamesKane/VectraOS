// SPDX-License-Identifier: BSD-2-Clause
// What generated interfaces (lib/idl) run on, and what they need from the thing
// that carries messages (system §3.3, §3.4). A carriage gives a client its four
// operations and a server its one; the dispatcher calls wire_dispatch or the
// generated wrapper of it.
//
// A call's result is an int32_t as on the wire: 0, the method's own error
// (positive), or a kernel status negated.
#pragma once
#include <wire/wire.h>

struct wire_responder;

// One method, or one event. The tables are generated.
struct wire_method {
    uint64_t ordinal;
    const struct wire_type *request, *reply; // null: empty; an event's is request
    const struct wire_type *errors;          // the method's error enum, or null
    bool one_way;
    // Calls the handler in `ops`. False if there is none. responder is null for
    // a one-way method and for an event.
    bool (*invoke)(const void *ops, void *ctx, void *request, struct wire_handles *handles,
                   struct wire_responder *responder);
};

struct wire_protocol {
    const char *name; // "library.Protocol"
    const struct wire_method *methods, *events;
    uint32_t method_count, event_count;
    const uint8_t *schema_hash; // 32 bytes, exchanged in attach
};

// ---- client ----

// A call in flight. The carriage fills pending and route; pending is what a
// wait set watches, and is zero once the call is over.
struct wire_call {
    struct handle pending;
    uint64_t route[2]; // the carriage's: where the reply will be
    uint32_t txid;
    const struct wire_method *method;
};

struct wire_client;

// Messages sent carry copies of their handles (kernel messages do): the library
// closes its own when the operation returns, so a carriage closes none.
struct wire_client_ops {
    // Sends request and does not wait, and is done with its bytes and handles on
    // return.
    enum vx_status (*start)(struct wire_client *c, struct wire_message *request, uint64_t deadline,
                            struct wire_call *call);
    // Copies the reply and its handles into reply. VX_WOULD_BLOCK while there is
    // none; any other status ends the call.
    enum vx_status (*finish)(struct wire_client *c, struct wire_call *call,
                             struct wire_message *reply);
    // Both, waiting.
    enum vx_status (*call)(struct wire_client *c, struct wire_message *request, uint64_t deadline,
                           struct wire_message *reply);
    // Ends the call for this side; the server is told (§3.3).
    void (*cancel)(struct wire_client *c, struct wire_call *call);
};

// A carriage embeds one. tx is where requests are built: 8-aligned, and used
// only until start or call returns, so one thread needs one.
struct wire_client {
    const struct wire_client_ops *ops;
    uint8_t *tx;
    size_t tx_capacity;
    uint32_t txid; // the last one used
};

// Handle fields of request name handles in `handles` (null if there are none),
// which are consumed. *out is a view into reply, good until reply is used again;
// reply's handles are taken from reply->handles, and what is not taken is closed
// then. out may be null if the reply is empty.
int32_t wire_call_sync(struct wire_client *c, const struct wire_method *method, const void *request,
                       struct wire_handles *handles, struct wire_message *reply, const void **out,
                       uint64_t deadline);
int32_t wire_call_start(struct wire_client *c, const struct wire_method *method,
                        const void *request, struct wire_handles *handles, uint64_t deadline,
                        struct wire_call *call);
// -VX_WOULD_BLOCK with call->pending still set while there is no reply.
int32_t wire_call_finish(struct wire_client *c, struct wire_call *call, struct wire_message *reply,
                         const void **out);
void wire_call_cancel(struct wire_client *c, struct wire_call *call);
// Closes the handles of a reply that were not taken.
void wire_message_release(struct wire_message *m);

// ---- server ----

// The way back to one caller. route is the carriage's (the session and the reply
// room); it travels with the token.
struct wire_return {
    struct reply_token token; // zero once answered
    uint64_t route[3];
};

struct wire_server;

struct wire_server_ops {
    // Sends a reply; one of size 0 is the empty answer to a one-way request.
    // Consumes the token whatever it returns; the handles are as for a request.
    enum vx_status (*reply)(struct wire_server *s, struct wire_return *to,
                            struct wire_message *reply);
};

// A carriage embeds one. tx is where replies are built.
struct wire_server {
    const struct wire_server_ops *ops;
    uint8_t *tx;
    size_t tx_capacity;
};

// The duty to answer one call. A handler answers it, or takes it with
// wire_responder_keep to answer later on the same thread.
struct wire_responder {
    struct wire_server *server;
    struct wire_return to;
    uint32_t txid;
    const struct wire_method *method;
};

// Answers with a result. On failure (a value that cannot be encoded, or too big)
// the responder still holds the call, and the handles are closed.
enum vx_status wire_respond(struct wire_responder *r, const void *reply,
                            struct wire_handles *handles);
// Answers with an error: positive from the method's enum, or a status negated.
enum vx_status wire_respond_error(struct wire_responder *r, int32_t code);
[[nodiscard]] struct wire_responder wire_responder_keep(struct wire_responder *r);
// Ends the call unanswered: the caller is told canceled. Also how a kept call is
// let go after CALL_GONE names its token.
void wire_responder_drop(struct wire_responder *r);

// Takes one request, a private copy of it, checks and decodes it and runs its
// method. Views and handles are good until the handler returns; handles it did
// not take are then closed, and debug builds overwrite the message. VX_INVALID
// means the request is malformed: its handles are closed and `to` is still the
// carriage's to answer (refused, §3.3). Otherwise the call has been dealt with.
enum vx_status wire_dispatch(const struct wire_protocol *p, const void *ops, void *ctx,
                             struct wire_server *s, struct wire_return *to,
                             struct wire_message *request);

// ---- events ----

enum wire_error wire_event_encode(struct wire_message *m, const struct wire_method *event,
                                  const void *value);
// VX_INVALID if malformed, VX_UNSUPPORTED if the event is not known or not
// handled. The message is overwritten.
enum vx_status wire_event_dispatch(const struct wire_protocol *p, const void *ops, void *ctx,
                                   struct wire_message *m);
