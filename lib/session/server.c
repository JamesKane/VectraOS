// SPDX-License-Identifier: BSD-2-Clause
// The server's end. Every call is answered, refused, or held in a list the
// CALL_GONE notice and the session's end walk.
#include "internal.h"

static struct session *find(struct session_server *s, uint64_t cookie)
{
    uint64_t index = cookie & 0xffff;
    if (!(cookie & SESSION_COOKIE) || index >= s->sessions || s->session[index].cookie != cookie)
        return nullptr;
    return &s->session[index];
}

uint32_t session_reply_room(const struct wire_responder *r)
{
    uint32_t room = (uint32_t)r->to.route[1], words = (VX_MSG_WORDS - WIRE_HANDLES) * 8;
    return room > words ? room : words;
}

// ---- held calls ----

static void unlink_held(struct session_held *h)
{
    h->previous->next = h->next;
    h->next->previous = h->previous;
    h->next = h->previous = nullptr;
}

static void drop_held(struct session_held *h)
{
    unlink_held(h);
    wire_responder_drop(&h->responder);
    if (h->gone)
        h->gone(h);
}

void session_hold(struct session *s, struct session_held *h, struct wire_responder *responder,
                  void (*gone)(struct session_held *h))
{
    struct session_held *ring = &s->server->held;
    *h = (struct session_held){.next = ring,
                               .previous = ring->previous,
                               .responder = wire_responder_keep(responder),
                               .session = s->cookie,
                               .gone = gone};
    ring->previous->next = h;
    ring->previous = h;
    if (!s->cookie)
        drop_held(h); // the handler ended the session first
}

struct wire_responder session_unhold(struct session_held *h)
{
    if (h->next)
        unlink_held(h);
    return wire_responder_keep(&h->responder);
}

// ---- the end of a session ----

// on_end is told if `tell`: not of a session the service never had.
static void end(struct session *s, bool tell)
{
    struct session_server *server = s->server;
    uint64_t cookie = s->cookie;
    if (!cookie)
        return;
    s->cookie = 0; // nothing more is answered or posted
    // A gone callback may drop others: look from the start each time.
    for (struct session_held *h = server->held.next; h != &server->held;) {
        if (h->session == cookie) {
            drop_held(h);
            h = server->held.next;
        } else {
            h = h->next;
        }
    }
    if (s->badge.value) {
        vx_destroy(s->badge); // calls still queued end REVOKED
        vx_close(&s->badge);
    }
    if (s->bell.value)
        vx_close(&s->bell);
    if (tell && server->config.on_end)
        server->config.on_end(server->config.ctx, s);
    if (s->base)
        vx_unmap(server->config.self, (uintptr_t)s->base, SESSION_PAGES(s->half) * VX_PAGE_SIZE);
    s->base = nullptr;
    if (s->memory.value)
        vx_close(&s->memory);
    s->ctx = nullptr;
}

void session_end(struct session *s)
{
    end(s, true);
}

// ---- replies ----

static void answer(struct reply_token *token, const struct vx_msg *m)
{
    enum vx_status status = vx_reply(token, m);
    if (status != VX_OK && token->value)
        vx_token_drop(token);
}

static void refuse(struct reply_token *token, enum session_refusal reason)
{
    struct vx_msg m = {.tag = session_tag(SESSION_REFUSED, 0), .words = 1, .word = {reason}};
    answer(token, &m);
}

static enum vx_status server_reply(struct wire_server *wire, struct wire_return *to,
                                   struct wire_message *reply)
{
    struct session_server *server = (struct session_server *)wire;
    struct session *s = find(server, to->route[0]);
    if (!s) {
        vx_token_drop(&to->token);
        return VX_REVOKED;
    }
    uint32_t offset = (uint32_t)(to->route[1] >> 32), size = (uint32_t)to->route[1];
    struct vx_msg m = {};
    if (reply->size <= (size_t)(VX_MSG_WORDS - reply->handles.count) * 8) {
        m.tag = session_tag(SESSION_REPLY_INLINE, reply->size);
        memcpy(m.word, reply->data, reply->size);
        m.words = (uint32_t)(reply->size / 8);
    } else if (reply->size <= size) {
        session_copy_in(s->base + s->half + offset, reply->data, reply->size);
        m.tag = session_tag(SESSION_REPLY_HALF, 0);
        m.word[m.words++] = reply->size;
    } else {
        refuse(&to->token, SESSION_TOO_BIG);
        return VX_LIMIT;
    }
    session_put_handles(&m, &reply->handles);
    enum vx_status status = vx_reply(&to->token, &m);
    if (status != VX_OK && to->token.value)
        vx_token_drop(&to->token);
    return status;
}

static const struct wire_server_ops server_ops = {.reply = server_reply};

// ---- attach ----

// The client's Memory and Doorbell, checked and taken into the session. A
// Memory that is eager and of a fixed size cannot fault under the server.
static enum session_refusal take(struct session *s, const struct vx_msg *m,
                                 struct wire_handles *got)
{
    const struct session_server_config *config = &s->server->config;
    uint64_t half = m->word[4];
    if (half % VX_PAGE_SIZE || half < SESSION_HALF_MIN)
        return SESSION_MALFORMED;
    if (half > SESSION_HALF_MAX)
        return SESSION_TOO_BIG;
    struct vx_info_result memory, bell;
    if (vx_info(got->handle[0], &memory) != VX_OK || vx_info(got->handle[1], &bell) != VX_OK ||
        memory.kind != VX_KIND_MEMORY || bell.kind != VX_KIND_DOORBELL ||
        !(bell.rights & VX_R_DOORBELL_RING) ||
        // Plain memory: uncached would fault the queue's atomics on arm64.
        memory.b != VX_MEM_EAGER || memory.a < SESSION_PAGES(half))
        return SESSION_MALFORMED;
    uint64_t at = 0;
    if (vx_map(config->self, got->handle[0], 0, SESSION_PAGES(half) * VX_PAGE_SIZE, 0,
               VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        return SESSION_MALFORMED;
    s->base = (uint8_t *)(uintptr_t)at;
    s->half = (uint32_t)half;
    s->memory = got->handle[0];
    s->bell = got->handle[1];
    got->count = 0;
    if (!queue_producer_attach(&s->events, s->base + 2 * half, QUEUE_AREA))
        return SESSION_MALFORMED;
    return 0;
}

static void attach(struct session_server *server, const struct vx_incoming *in,
                   struct wire_handles *got, struct reply_token *token)
{
    const struct vx_msg *m = &in->msg;
    if (m->words != 7 || got->count != 2) {
        refuse(token, SESSION_MALFORMED);
        return;
    }
    if (memcmp(m->word, server->config.protocol->schema_hash, 32)) {
        refuse(token, SESSION_SCHEMA);
        return;
    }
    // One session a grant; the endpoint itself is nobody in particular.
    struct session *s = nullptr;
    uint32_t held = 0, most = server->config.per_grant ? server->config.per_grant : 1;
    for (uint32_t i = 0; i < server->sessions; i++) {
        struct session *t = &server->session[i];
        if (t->cookie && in->cookie && t->grant == in->cookie)
            held++;
        if (!t->cookie && !s)
            s = t;
    }
    if (held >= most) {
        refuse(token, SESSION_HAS_SESSION);
        return;
    }
    if (!s) {
        refuse(token, SESSION_NO_ROOM);
        return;
    }
    *s = (struct session){.server = server, .grant = in->cookie};
    // Never an earlier instance's: a client's old session badge may still reach
    // the endpoint after its server was restarted (system §5.1).
    uint64_t number = server->next++ & ((SESSION_COOKIE - 1) >> 16);
    s->cookie = SESSION_COOKIE | number << 16 | (uint64_t)(s - server->session);
    enum session_refusal why = take(s, m, got);
    struct handle badge = {}, theirs = {};
    if (!why &&
        (vx_badge_create(server->config.endpoint, s->cookie, &badge) != VX_OK ||
         vx_duplicate(badge, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL, &theirs) != VX_OK))
        why = SESSION_NO_ROOM;
    // What stays here can only destroy: the client's close is then the last.
    if (badge.value)
        vx_attenuate(badge, VX_R_DESTROY | VX_R_INSPECT);
    s->badge = badge;
    if (!why && server->config.on_attach)
        why = server->config.on_attach(server->config.ctx, s);
    if (why) {
        end(s, false);
        refuse(token, why);
    } else {
        struct vx_msg reply = {.tag = session_tag(SESSION_ATTACHED, 0),
                               .words = 1,
                               .handles = 1,
                               .word = {theirs.value}};
        answer(token, &reply);
    }
    if (theirs.value)
        vx_close(&theirs);
}

// ---- receive ----

// Copies the request into rx and dispatches it. The handles in `got` go with it.
static void request(struct session_server *server, struct session *s, const struct vx_msg *m,
                    struct wire_handles *got, struct reply_token *token)
{
    uint32_t words = m->words - got->count;
    uint32_t kind = (uint32_t)m->tag;
    uint64_t room = words ? m->word[0] : 0;
    uint32_t offset = (uint32_t)(room >> 32), size = (uint32_t)room;
    if (!words || offset % 8 || size > s->half || offset > s->half - size)
        goto malformed;
    size_t length;
    if (kind == SESSION_INLINE) {
        length = m->tag >> 32;
        if (length % 8 || length > (size_t)(words - 1) * 8)
            goto malformed;
        memcpy(server->rx, &m->word[1], length);
    } else if (kind == SESSION_HALF && words == 2) {
        uint32_t at = (uint32_t)(m->word[1] >> 32);
        length = (uint32_t)m->word[1];
        if (length > WIRE_MAX) {
            refuse(token, SESSION_TOO_BIG);
            return;
        }
        if (length % 8 || at % 8 || length > s->half || at > s->half - length)
            goto malformed;
        session_copy_out(server->rx, s->base + at, length);
    } else {
        goto malformed;
    }
    struct wire_message message = {
        .data = server->rx, .size = length, .capacity = sizeof server->rx, .handles = *got};
    got->count = 0;
    struct wire_return to = {.token = vx_token_keep(token), .route = {s->cookie, room}};
    session_handler_depth++;
    enum vx_status status =
        wire_dispatch(server->config.protocol, server->config.ops, s, &server->wire, &to, &message);
    session_handler_depth--;
    if (status != VX_OK && to.token.value)
        refuse(&to.token, SESSION_MALFORMED);
    return;
malformed:
    refuse(token, SESSION_MALFORMED);
}

static void kernel(struct session_server *server, struct vx_incoming *in)
{
    if (!in->token.value && in->msg.tag == VX_TAG_BADGE_GONE && in->cookie & SESSION_COOKIE) {
        struct session *s = find(server, in->cookie);
        if (s)
            session_end(s);
    } else if (!in->token.value && in->msg.tag == VX_TAG_CALL_GONE && in->msg.words >= 1) {
        for (struct session_held *h = server->held.next; h != &server->held; h = h->next) {
            if (h->responder.to.token.value == in->msg.word[0]) {
                drop_held(h);
                return;
            }
        }
    } else if (server->config.on_kernel) {
        struct wire_handles got = {};
        session_take_handles(&got, &in->msg);
        server->config.on_kernel(server->config.ctx, in);
        wire_handles_close(&got);
    }
    if (in->token.value)
        vx_token_drop(&in->token);
}

enum vx_status session_server_receive(struct session_server *server, uint64_t deadline)
{
    VX_INCOMING(in);
    enum vx_status status = vx_recv(server->config.endpoint, &in, deadline, 0);
    if (status != VX_OK)
        return status;
    if (in.flags & VX_RECEIVED_KERNEL) {
        kernel(server, &in);
        return VX_OK;
    }
    struct wire_handles got = {};
    session_take_handles(&got, &in.msg);
    if (in.flags & VX_RECEIVED_HANDLES_LOST) {
        refuse(&in.token, SESSION_MALFORMED);
    } else if (in.cookie & SESSION_COOKIE) {
        struct session *s = find(server, in.cookie);
        if (!s)
            refuse(&in.token, SESSION_NO_SESSION);
        else if ((uint32_t)in.msg.tag == SESSION_ATTACH)
            refuse(&in.token, SESSION_HAS_SESSION);
        else
            request(server, s, &in.msg, &got, &in.token);
    } else if ((uint32_t)in.msg.tag == SESSION_ATTACH) {
        attach(server, &in, &got, &in.token);
    } else {
        refuse(&in.token, SESSION_NO_SESSION);
    }
    wire_handles_close(&got);
    return VX_OK;
}

void session_server_init(struct session_server *s, const struct session_server_config *config,
                         struct session *sessions, uint32_t count)
{
    s->wire = (struct wire_server){.ops = &server_ops, .tx = s->tx, .tx_capacity = sizeof s->tx};
    s->config = *config;
    s->session = sessions;
    s->sessions = count < 0x10000 ? count : 0xffff;
    s->held = (struct session_held){.next = &s->held, .previous = &s->held};
    if (vx_random_read(&s->next, sizeof s->next) != VX_OK)
        s->next = 1;
    for (uint32_t i = 0; i < count; i++)
        sessions[i] = (struct session){.server = s};
}

void session_server_close(struct session_server *s)
{
    for (uint32_t i = 0; i < s->sessions; i++)
        session_end(&s->session[i]);
}

// ---- events ----

static enum queue_status post(struct session *s, int key, const struct wire_method *event,
                              const void *value, uint64_t time)
{
    struct session_server *server = s->server;
    if (!s->cookie)
        return QUEUE_BROKEN;
    struct wire_message m = {.data = server->event, .capacity = sizeof server->event};
    enum wire_error error = wire_event_encode(&m, event, value);
    if (error)
        return QUEUE_TOO_BIG;
    bool ring_peer = false;
    enum queue_status status =
        key < 0 ? queue_post_edge(&s->events, m.data, m.size, time, &ring_peer)
                : queue_post_state(&s->events, (unsigned)key, m.data, m.size, time, &ring_peer);
    if (ring_peer)
        vx_doorbell_ring(s->bell);
    return status;
}

enum queue_status session_post(struct session *s, const struct wire_method *event,
                               const void *value, uint64_t time)
{
    return post(s, -1, event, value, time);
}

enum queue_status session_post_state(struct session *s, unsigned key,
                                     const struct wire_method *event, const void *value,
                                     uint64_t time)
{
    return key < QUEUE_STATES ? post(s, (int)key, event, value, time) : QUEUE_TOO_BIG;
}

void session_flush(struct session *s, struct queue_backlog *backlog)
{
    bool ring_peer = false;
    queue_backlog_flush(backlog, &s->events, &ring_peer);
    if (ring_peer)
        vx_doorbell_ring(s->bell);
}
