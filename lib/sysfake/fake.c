// SPDX-License-Identifier: BSD-2-Clause
// Objects are never reused within a reset, so a stale reference finds a dead
// one and not a new one.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sysfake/fake.h>

enum { OBJECTS = 512, HANDLES = 512 };

enum state { QUEUED, TAKEN, DONE, COLLECTED };

struct object {
    enum vx_kind kind;
    // endpoint
    unsigned reply_handles;
    bool closed;
    vx_fake_server *server;
    void *ctx;
    // badge
    struct object *endpoint; // also a call's
    uint64_t cookie;
    unsigned call_handles;
    bool gone;
    bool badge_notice; // to be delivered
    // call
    enum state state;
    uint32_t status;
    struct object *badge;
    struct vx_msg msg; // the request, then the reply
    vx_handle token;   // as the server holds it
    bool gone_notice;
};

struct entry {
    struct object *object;
    uint32_t rights, generation;
    bool token; // a call held as its reply token
};

static struct object objects[OBJECTS];
static unsigned object_count;
static struct entry entries[HANDLES];
static void (*panic_hook)(void);

void panic_write(const char *text, size_t n)
{
    fwrite(text, 1, n, stderr);
}

void panic_halt(void)
{
    if (panic_hook)
        panic_hook();
    abort();
}

void vx_fake_on_panic(void (*hook)(void))
{
    panic_hook = hook;
}

void vx_fake_reset(void)
{
    memset(objects, 0, sizeof objects);
    object_count = 0;
    for (unsigned i = 0; i < HANDLES; i++)
        entries[i].object = nullptr; // generations go on
}

unsigned vx_fake_handles(void)
{
    unsigned n = 0;
    for (unsigned i = 0; i < HANDLES; i++)
        n += entries[i].object != nullptr;
    return n;
}

static struct object *make(enum vx_kind kind)
{
    if (object_count == OBJECTS)
        panic("fake: out of objects");
    struct object *o = &objects[object_count++];
    o->kind = kind;
    return o;
}

static struct entry *lookup(vx_handle h)
{
    unsigned slot = h & 0xffffff;
    if (slot >= HANDLES || !entries[slot].object || entries[slot].generation != h >> 24)
        return nullptr;
    return &entries[slot];
}

static vx_handle install(struct object *o, uint32_t rights, bool token)
{
    for (unsigned i = 0; i < HANDLES; i++) {
        if (entries[i].object)
            continue;
        entries[i] = (struct entry){o, rights, entries[i].generation + 1, token};
        if (o->kind == VX_KIND_ENDPOINT && rights & VX_R_ENDPOINT_REPLY)
            o->reply_handles++;
        if (o->kind == VX_KIND_BADGE && rights & VX_R_BADGE_CALL)
            o->call_handles++;
        return (uint64_t)entries[i].generation << 24 | i;
    }
    panic("fake: out of handles");
}

static void finish(struct object *call, uint32_t status)
{
    call->state = DONE;
    call->status = status;
}

// The caller gave up: a server that holds the call is told.
static void abandon(struct object *call, uint32_t status)
{
    if (call->state != QUEUED && call->state != TAKEN)
        return;
    call->gone_notice = call->state == TAKEN && lookup(call->token);
    finish(call, status);
}

static void end_badge(struct object *badge)
{
    if (badge->gone)
        return;
    badge->gone = true;
    badge->badge_notice = !badge->endpoint->closed;
    for (unsigned i = 0; i < object_count; i++) {
        struct object *c = &objects[i];
        if (c->kind == VX_KIND_PENDING && c->badge == badge && c->state == QUEUED)
            finish(c, VX_REVOKED);
    }
}

static void end_endpoint(struct object *e)
{
    e->closed = true;
    for (unsigned i = 0; i < object_count; i++) {
        struct object *c = &objects[i];
        if (c->kind == VX_KIND_PENDING && c->endpoint == e && c->state == QUEUED)
            finish(c, VX_REVOKED);
    }
}

// The entry goes, and with it whatever it was the last of.
static void drop(struct entry *h, uint32_t rights_lost, bool closing)
{
    struct object *o = h->object;
    if (closing)
        h->object = nullptr;
    if (o->kind == VX_KIND_ENDPOINT && rights_lost & VX_R_ENDPOINT_REPLY && !--o->reply_handles)
        end_endpoint(o);
    if (o->kind == VX_KIND_BADGE && rights_lost & VX_R_BADGE_CALL && !--o->call_handles)
        end_badge(o);
    if (closing && o->kind == VX_KIND_PENDING) {
        if (!h->token)
            abandon(o, VX_CANCELED);
        else if (o->state == TAKEN)
            finish(o, VX_CANCELED);
    }
}

// Steps 2 and 3 of the check order for one handle.
static uint32_t check(vx_handle value, enum vx_kind kind, enum vx_kind other, uint32_t rights,
                      struct entry **out)
{
    struct entry *h = lookup(value);
    if (!h)
        return VX_BAD_HANDLE;
    struct object *o = h->object;
    if ((o->kind == VX_KIND_ENDPOINT && o->closed) || (o->kind == VX_KIND_BADGE && o->gone))
        return VX_REVOKED;
    enum vx_kind is = o->kind == VX_KIND_PENDING && h->token ? VX_KIND_REPLY : o->kind;
    if (kind != VX_KIND_NONE && is != kind && is != other)
        return VX_BAD_HANDLE;
    if (rights & ~h->rights)
        return VX_NO_RIGHTS;
    *out = h;
    return VX_OK;
}

// A message as it leaves: the words copied, the handles held as they are now.
static uint32_t stage(struct vx_msg *to, const struct vx_msg *from, struct entry *held)
{
    if (!from || from->words > VX_MSG_WORDS || from->handles > VX_MSG_HANDLES ||
        from->handles > from->words)
        return VX_INVALID;
    for (uint32_t i = 0; i < from->handles; i++) {
        struct entry *h = lookup(from->word[from->words - from->handles + i]);
        if (!h)
            return VX_BAD_HANDLE;
        if (!(h->rights & VX_R_GRANT))
            return VX_NO_RIGHTS;
        held[i] = *h;
    }
    *to = *from;
    return VX_OK;
}

// Staged handles travel in the message's words: object index and rights.
static uint32_t send(struct vx_msg *to, const struct vx_msg *from)
{
    struct entry held[VX_MSG_HANDLES];
    struct vx_msg copy;
    uint32_t status = stage(&copy, from, held);
    if (status != VX_OK)
        return status;
    for (uint32_t i = 0; i < copy.handles; i++) {
        struct object *o = held[i].object;
        if (o->kind == VX_KIND_ENDPOINT && held[i].rights & VX_R_ENDPOINT_REPLY)
            o->reply_handles++; // a staged handle keeps it alive
        if (o->kind == VX_KIND_BADGE && held[i].rights & VX_R_BADGE_CALL)
            o->call_handles++;
        copy.word[copy.words - copy.handles + i] =
            (uint64_t)held[i].rights << 32 | (uint64_t)(o - objects);
    }
    *to = copy;
    return VX_OK;
}

static void deliver(struct vx_msg *to, const struct vx_msg *from)
{
    memcpy(to, from, offsetof(struct vx_msg, word) + from->words * sizeof from->word[0]);
    for (uint32_t i = 0; i < from->handles; i++) {
        uint32_t at = from->words - from->handles + i;
        struct object *o = &objects[from->word[at] & UINT32_MAX];
        uint32_t rights = (uint32_t)(from->word[at] >> 32);
        to->word[at] = install(o, rights, false);
        if (o->kind == VX_KIND_ENDPOINT && rights & VX_R_ENDPOINT_REPLY)
            o->reply_handles--;
        if (o->kind == VX_KIND_BADGE && rights & VX_R_BADGE_CALL)
            o->call_handles--;
    }
}

static uint32_t send_call(vx_handle to, const struct vx_msg *msg, struct object **out)
{
    struct entry *h;
    uint32_t status = check(to, VX_KIND_ENDPOINT, VX_KIND_BADGE, 0, &h);
    if (status != VX_OK)
        return status;
    struct object *o = h->object, *badge = o->kind == VX_KIND_BADGE ? o : nullptr;
    if (!(h->rights & (badge ? VX_R_BADGE_CALL : VX_R_ENDPOINT_CALL)))
        return VX_NO_RIGHTS;
    struct object *e = badge ? badge->endpoint : o;
    if (e->closed)
        return VX_REVOKED;
    struct vx_msg staged;
    status = send(&staged, msg);
    if (status != VX_OK)
        return status;
    struct object *c = make(VX_KIND_PENDING);
    c->endpoint = e;
    c->badge = badge;
    c->cookie = badge ? badge->cookie : 0;
    c->msg = staged;
    *out = c;
    return VX_OK;
}

static uint32_t collect(struct object *c, struct vx_msg *reply)
{
    uint32_t status = c->status;
    if (status == VX_OK)
        deliver(reply, &c->msg);
    c->state = COLLECTED;
    return status;
}

static void notice(struct vx_received *out, enum vx_tag tag, uint64_t cookie, uint64_t token)
{
    *out = (struct vx_received){.flags = VX_RECEIVED_KERNEL, .cookie = cookie, .token = token};
    out->msg.tag = tag;
}

static uint32_t receive(struct object *e, struct vx_received *out, uint64_t deadline)
{
    for (unsigned i = 0; i < object_count; i++) {
        struct object *o = &objects[i];
        if (o->endpoint != e)
            continue;
        if (o->kind == VX_KIND_BADGE && o->badge_notice) {
            o->badge_notice = false;
            notice(out, VX_TAG_BADGE_GONE, o->cookie, 0);
            return VX_OK;
        }
        if (o->kind == VX_KIND_PENDING && o->gone_notice) {
            o->gone_notice = false;
            notice(out, VX_TAG_CALL_GONE, o->cookie, o->token);
            return VX_OK;
        }
    }
    for (unsigned i = 0; i < object_count; i++) {
        struct object *c = &objects[i];
        if (c->kind != VX_KIND_PENDING || c->endpoint != e || c->state != QUEUED)
            continue;
        c->state = TAKEN;
        c->token = install(c, 0, true);
        *out = (struct vx_received){
            .flags = c->badge ? VX_RECEIVED_BADGE : 0, .cookie = c->cookie, .token = c->token};
        deliver(&out->msg, &c->msg);
        return VX_OK;
    }
    return deadline == 1 ? VX_WOULD_BLOCK : VX_TIMED_OUT;
}

static uint32_t do_recv(vx_handle endpoint, struct vx_received *out, uint64_t deadline)
{
    struct entry *h;
    uint32_t status = check(endpoint, VX_KIND_ENDPOINT, VX_KIND_NONE, VX_R_ENDPOINT_REPLY, &h);
    return status == VX_OK ? receive(h->object, out, deadline) : status;
}

static uint32_t do_reply(vx_handle token, const struct vx_msg *msg)
{
    struct entry *h;
    uint32_t status = check(token, VX_KIND_REPLY, VX_KIND_NONE, 0, &h);
    if (status != VX_OK)
        return status;
    struct object *c = h->object;
    struct vx_msg staged;
    status = send(&staged, msg);
    if (status != VX_OK)
        return status; // the token stays
    h->object = nullptr;
    if (c->state != TAKEN)
        return VX_REVOKED;
    c->msg = staged;
    finish(c, VX_OK);
    return VX_OK;
}

static uint32_t handle_op(enum vx_op op, uint64_t a0, uint64_t a1, uint64_t a2, struct vx_result *r)
{
    struct entry *h = lookup(a0);
    if (!h)
        return VX_BAD_HANDLE;
    if (op == VX_OP_close) {
        drop(h, h->rights, true);
        return VX_OK;
    }
    uint32_t status = check(a0, VX_KIND_NONE, VX_KIND_NONE, 0, &h);
    if (status != VX_OK)
        return status;
    switch (op) {
    case VX_OP_attenuate: {
        if (a1 & ~(uint64_t)h->rights)
            return VX_INVALID;
        uint32_t lost = h->rights & ~(uint32_t)a1;
        h->rights = (uint32_t)a1;
        drop(h, lost, false);
        return VX_OK;
    }
    case VX_OP_copy:
        if (a2)
            return VX_UNSUPPORTED; // there are no other domains
        if (!(h->rights & VX_R_GRANT))
            return VX_NO_RIGHTS;
        if (a1 & ~(uint64_t)h->rights)
            return VX_INVALID;
        r->r1 = install(h->object, (uint32_t)a1, false);
        return VX_OK;
    case VX_OP_info:
        if (!(h->rights & VX_R_INSPECT))
            return VX_NO_RIGHTS;
        r->r1 = h->object->kind;
        r->r2 = h->rights;
        return VX_OK;
    default: // destroy, of a badge
        if (h->object->kind != VX_KIND_BADGE)
            return VX_BAD_HANDLE;
        if (!(h->rights & VX_R_DESTROY))
            return VX_NO_RIGHTS;
        end_badge(h->object);
        return VX_OK;
    }
}

static uint32_t operate(enum vx_op op, const uint64_t a[6], struct vx_result *r)
{
    const void *in = (const void *)(uintptr_t)a[1];
    struct entry *h;
    struct object *c;
    uint32_t status;
    switch (op) {
    case VX_OP_close:
    case VX_OP_attenuate:
    case VX_OP_copy:
    case VX_OP_info:
    case VX_OP_destroy:
        return handle_op(op, a[0], a[1], a[2], r);
    case VX_OP_endpoint_create:
        r->r1 =
            install(make(VX_KIND_ENDPOINT),
                    VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL | VX_R_ENDPOINT_REPLY, false);
        return VX_OK;
    case VX_OP_badge_create:
        status = check(a[0], VX_KIND_ENDPOINT, VX_KIND_NONE, VX_R_ENDPOINT_REPLY, &h);
        if (status != VX_OK)
            return status;
        c = make(VX_KIND_BADGE);
        c->endpoint = h->object;
        c->cookie = a[1];
        r->r1 = install(c, VX_R_GRANT | VX_R_INSPECT | VX_R_DESTROY | VX_R_BADGE_CALL, false);
        return VX_OK;
    case VX_OP_call:
        if (a[3] == 1)
            return VX_INVALID;
        status = send_call(a[0], in, &c);
        if (status != VX_OK)
            return status;
        if (c->endpoint->server) {
            // The server borrows a handle for the length of the call.
            vx_handle lent = install(c->endpoint, VX_R_ENDPOINT_REPLY, false);
            c->endpoint->server(c->endpoint->ctx, (struct handle){lent});
            if (lookup(lent))
                drop(lookup(lent), VX_R_ENDPOINT_REPLY, true);
        }
        if (c->state != DONE)
            abandon(c, VX_TIMED_OUT);
        return collect(c, (struct vx_msg *)(uintptr_t)a[2]);
    case VX_OP_call_start:
        if (a[2] == 1)
            return VX_INVALID;
        status = send_call(a[0], in, &c);
        if (status == VX_OK)
            r->r1 = install(c, VX_R_INSPECT, false);
        return status;
    case VX_OP_call_result:
    case VX_OP_call_cancel:
        status = check(a[0], VX_KIND_PENDING, VX_KIND_NONE, 0, &h);
        if (status != VX_OK)
            return status;
        c = h->object;
        if (op == VX_OP_call_cancel) {
            abandon(c, VX_CANCELED);
            return VX_OK;
        }
        if (c->state == COLLECTED)
            return VX_REVOKED;
        if (c->state != DONE)
            return VX_WOULD_BLOCK;
        return collect(c, (struct vx_msg *)(uintptr_t)a[1]);
    case VX_OP_recv:
        return do_recv(a[0], (struct vx_received *)(uintptr_t)a[1], a[2]);
    case VX_OP_reply:
        return do_reply(a[0], in);
    case VX_OP_reply_recv:
        status = check(a[2], VX_KIND_ENDPOINT, VX_KIND_NONE, VX_R_ENDPOINT_REPLY, &h);
        if (status == VX_OK)
            status = do_reply(a[0], in);
        return status == VX_OK ? do_recv(a[2], (struct vx_received *)(uintptr_t)a[3], a[4])
                               : status;
    default:
        return VX_UNSUPPORTED;
    }
}

struct vx_result vx_call(enum vx_op op, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                         uint64_t a4, uint64_t a5)
{
    const uint64_t a[6] = {a0, a1, a2, a3, a4, a5};
    struct vx_result r = {};
    r.status = operate(op, a, &r);
    return r;
}

void vx_fake_serve(struct handle endpoint, vx_fake_server *server, void *ctx)
{
    struct entry *h = lookup(endpoint.value);
    if (!h || h->object->kind != VX_KIND_ENDPOINT)
        panic("fake: not an endpoint");
    h->object->server = server;
    h->object->ctx = ctx;
}
