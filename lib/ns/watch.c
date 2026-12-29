// SPDX-License-Identifier: BSD-2-Clause
// Watches (system §4.6, §5.1): each is a fid on a session and the events that
// come for it. What a lost queue or a restarted server leaves unsaid becomes one
// overflow, after the node is found and watched again.
#include "internal.h"

static void build_watch(struct node_builder *b, uint32_t fid)
{
    node_build_watch(b, fid, 0);
}

// Walks to the watch's node and watches it. A status negated or a node_error.
static int32_t watch_again(struct ns_hub *hub, struct ns_watch *w)
{
    struct conn *c = w->conn;
    int32_t result = 0;
    for (unsigned attempt = 0;; attempt++) {
        enum vx_status status = ns_conn_ready(hub, c);
        if (status != VX_OK) {
            result = -(int32_t)status;
            if (ns_retry(hub, c, &result, true, attempt))
                continue;
            return result;
        }
        uint32_t fid = ns_fid_new(c), instance = c->instance;
        if (!fid)
            return NODE_ERROR_NO_SPACE;
        node_build(&c->batch);
        uint32_t walks = ns_build_walk(&c->batch, fid, w->path);
        build_watch(&c->batch, fid);
        if (!walks || c->batch.full) {
            ns_fid_free(c, fid);
            return NODE_ERROR_TOO_MANY_NAMES;
        }
        const struct node_batch_reply *reply;
        result = ns_send(hub, c, &reply, ns_deadline(hub));
        if (result) {
            bool again = ns_retry(hub, c, &result, true, attempt);
            ns_clunk(hub, c, fid, instance);
            if (again)
                continue;
            return result;
        }
        result = node_reply_check(&c->batch, reply);
        if (result) {
            if (!reply->failure || reply->failure->index)
                ns_clunk(hub, c, fid, instance);
            else
                ns_fid_free(c, fid);
            return result;
        }
        w->fid = fid;
        w->instance = instance;
        w->lost = false;
        return 0;
    }
}

static void say(struct ns_hub *hub, struct ns_watch *w, enum node_change_kind kind,
                const char *name)
{
    hub->delivered++;
    w->changed(w->ctx, kind, name);
}

int32_t ns_watch(struct ns *ns, const char *path, ns_watch_fn *changed, void *ctx,
                 struct ns_watch **out)
{
    *out = nullptr;
    struct ns_hub *hub = ns->hub;
    unsigned i = 0;
    while (i < NS_WATCHES_MAX && hub->watch[i].conn)
        i++;
    if (i == NS_WATCHES_MAX)
        return NODE_ERROR_NO_SPACE;
    // The member that holds the path now is the one watched.
    struct ns_file *f;
    int32_t result = ns_open(ns, path, &f);
    if (result)
        return result;
    if (!f->conn) {
        ns_close(f);
        return NODE_ERROR_UNSUPPORTED; // made up here: nobody to say it changed
    }
    char *under_root = ns_path_under(ns, path, f->conn);
    struct conn *c = f->conn;
    c->refs++;
    ns_close(f);
    struct ns_watch *w = &hub->watch[i];
    *w = (struct ns_watch){
        .hub = hub, .conn = c, .path = under_root, .changed = changed, .ctx = ctx};
    result = under_root ? watch_again(hub, w) : NODE_ERROR_NO_SPACE;
    if (result) {
        vx_free(w->path);
        w->conn = nullptr;
        ns_conn_put(hub, c);
        return result;
    }
    hub->refs++;
    *out = w;
    return 0;
}

void ns_unwatch(struct ns_watch *w)
{
    if (!w || !w->conn)
        return;
    struct ns_hub *hub = w->hub;
    struct conn *c = w->conn;
    if (!w->lost && !w->over)
        ns_clunk(hub, c, w->fid, w->instance);
    vx_free(w->path);
    w->conn = nullptr;
    ns_conn_put(hub, c);
    ns_hub_put(hub);
}

// ---- events ----

static struct ns_watch *watch_of(struct ns_hub *hub, const struct conn *c, uint32_t fid)
{
    for (unsigned i = 0; i < NS_WATCHES_MAX; i++) {
        struct ns_watch *w = &hub->watch[i];
        if (w->conn == c && !w->lost && !w->over && w->fid == fid && w->instance == c->instance)
            return w;
    }
    return nullptr;
}

struct from {
    struct ns_hub *hub;
    struct conn *conn;
};

static void on_changed(void *ctx, const struct node_changed_event *event)
{
    const struct from *from = ctx;
    struct ns_watch *w = watch_of(from->hub, from->conn, event->fid);
    if (!w || event->name.count > NODE_MAX_NAME)
        return;
    char name[NODE_MAX_NAME + 1];
    memcpy(name, event->name.data, event->name.count);
    name[event->name.count] = '\0';
    say(from->hub, w, event->kind, name);
}

static const struct node_event_ops events = {.changed = on_changed};

static void overflow_all(struct ns_hub *hub, const struct conn *c)
{
    for (unsigned i = 0; i < NS_WATCHES_MAX; i++) {
        struct ns_watch *w = &hub->watch[i];
        if (w->conn == c && !w->lost && !w->over)
            say(hub, w, NODE_CHANGE_KIND_OVERFLOW, "");
    }
}

// Takes what the session has, a queue's worth at most: a server that keeps
// posting is heard again on the next pass. The callbacks may end watches and
// make calls.
static void drain(struct ns_hub *hub, struct conn *c)
{
    uint32_t instance = c->instance;
    struct queue_event event;
    c->refs++; // a callback may let the last one go
    for (unsigned n = 0;
         n < QUEUE_SLOTS && c->instance == instance && session_client_next(&c->client, &event);
         n++) {
        struct from from = {hub, c};
        if (event.kind == QUEUE_LOST)
            overflow_all(hub, c);
        else
            session_client_event(&c->client, &events, &from, &event);
    }
    ns_conn_put(hub, c);
}

static void pump(struct ns_hub *hub)
{
    for (unsigned i = 0; i < NS_CONNS_MAX; i++) {
        struct conn *c = hub->conn[i];
        if (!c || !c->client.session.value)
            continue;
        uint64_t bits;
        vx_signal_wait(c->client.signal, SESSION_RING, 1, 0, &bits);
        bool gone = session_client_gone(&c->client);
        drain(hub, c); // what a server said before it went
        if (gone && hub->conn[i] == c && c->client.session.value)
            ns_conn_reset(hub, c);
    }
    for (unsigned i = 0; i < NS_WATCHES_MAX; i++) {
        struct ns_watch *w = &hub->watch[i];
        if (!w->conn || !w->lost || w->over)
            continue;
        int32_t result = watch_again(hub, w);
        if (!result) {
            say(hub, w, NODE_CHANGE_KIND_OVERFLOW, "");
        } else if (result == NODE_ERROR_NOT_FOUND || result == NODE_ERROR_NOT_DIRECTORY) {
            w->over = true;
            say(hub, w, NODE_CHANGE_KIND_REMOVED, "");
        } // else the server is not back: the next pass tries again
    }
}

int32_t ns_wait(struct ns *ns, uint64_t deadline)
{
    struct ns_hub *hub = ns->hub;
    hub->delivered = 0;
    for (;;) {
        pump(hub);
        if (hub->delivered)
            return 0;
        // On every pass: a server whose queue is never empty is not slept on,
        // so the wait set would never say.
        if (deadline && ns_now() >= deadline)
            return -(int32_t)(deadline == 1 ? VX_WOULD_BLOCK : VX_TIMED_OUT);
        // Say that we wait, so the servers ring; what came first is not slept on.
        bool pending = false;
        for (unsigned i = 0; i < NS_CONNS_MAX; i++) {
            if (hub->conn[i] && !session_client_wait_begin(&hub->conn[i]->client))
                pending = true;
        }
        struct vx_event event;
        uint64_t count = 0;
        enum vx_status status = VX_OK;
        if (!pending)
            status = vx_waitset_wait(hub->set, &event, 1, deadline, 0, &count);
        for (unsigned i = 0; i < NS_CONNS_MAX; i++) {
            if (hub->conn[i])
                session_client_wait_end(&hub->conn[i]->client);
        }
        if (status != VX_OK) {
            pump(hub);
            return hub->delivered ? 0 : -(int32_t)status;
        }
    }
}
