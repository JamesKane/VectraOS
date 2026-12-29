// SPDX-License-Identifier: BSD-2-Clause
// Watch (system §4.6): each watcher has a bounded queue of unsent events, whose
// last becomes one `overflow` when more come; a watched node keeps its latest
// changes for `since`.
#include "internal.h"

static char *copy(struct nodetree *t, const char *name, size_t size)
{
    char *p = size ? node_alloc(t, size) : nullptr;
    if (p)
        memcpy(p, name, size);
    return p;
}

static void push(struct watch *w, uint64_t seq, enum node_change_kind kind, const char *name,
                 size_t size)
{
    struct nodetree *t = w->session->tree;
    char *held = nullptr;
    if (w->count < NODETREE_EVENT_QUEUE && kind != NODE_CHANGE_KIND_OVERFLOW) {
        held = copy(t, name, size);
        if (size && !held)
            kind = NODE_CHANGE_KIND_OVERFLOW; // a name lost: look again
    }
    if (kind == NODE_CHANGE_KIND_OVERFLOW)
        size = 0;
    struct change *last =
        w->count ? &w->entry[(w->first + w->count - 1) % NODETREE_EVENT_QUEUE] : nullptr;
    if (last && (last->kind == NODE_CHANGE_KIND_OVERFLOW || w->count == NODETREE_EVENT_QUEUE)) {
        node_free(t, last->name);
        node_free(t, held);
        *last = (struct change){seq, NODE_CHANGE_KIND_OVERFLOW, nullptr, 0};
        return;
    }
    w->entry[(w->first + w->count) % NODETREE_EVENT_QUEUE] =
        (struct change){seq, kind, held, (uint32_t)size};
    if (!w->count++ && w->session->config.events_pending)
        w->session->config.events_pending(w->session->config.ctx);
}

static void record(struct treenode *n, uint64_t seq, enum node_change_kind kind, const char *name,
                   size_t size)
{
    struct change_log *log = n->log;
    char *held = copy(n->tree, name, size);
    if (size && !held) {
        log->floor = seq; // it no longer reaches back past this
        return;
    }
    if (log->count == NODETREE_WATCH_LOG) {
        struct change *oldest = &log->entry[log->first];
        log->floor = oldest->seq;
        node_free(n->tree, oldest->name);
        log->first = (log->first + 1) % NODETREE_WATCH_LOG;
        log->count--;
    }
    log->entry[(log->first + log->count++) % NODETREE_WATCH_LOG] =
        (struct change){seq, kind, held, (uint32_t)size};
}

void node_notify(struct treenode *n, uint64_t seq, enum node_change_kind kind, const char *name,
                 size_t size)
{
    if (n->log)
        record(n, seq, kind, name, size);
    for (struct watch *w = n->watches; w; w = w->next_of_node)
        push(w, seq, kind, name, size);
}

void node_log_free(struct treenode *n)
{
    if (!n->log)
        return;
    for (uint32_t i = 0; i < n->log->count; i++)
        node_free(n->tree, n->log->entry[(n->log->first + i) % NODETREE_WATCH_LOG].name);
    node_free(n->tree, n->log);
    n->log = nullptr;
}

static void clear(struct watch *w)
{
    for (uint32_t i = 0; i < w->count; i++)
        node_free(w->session->tree, w->entry[(w->first + i) % NODETREE_EVENT_QUEUE].name);
    w->first = w->count = 0;
}

enum node_error node_watch(struct nodetree_session *s, struct fid *f, uint64_t since, uint64_t *seq)
{
    struct nodetree *t = s->tree;
    struct treenode *n = f->node;
    if (since > t->seq)
        return NODE_ERROR_STALE; // from another instance
    if (!f->watch && s->watch_count == NODETREE_MAX_WATCHES)
        return NODE_ERROR_NO_SPACE;
    if (!n->log) {
        n->log = node_alloc(t, sizeof *n->log);
        if (!n->log)
            return NODE_ERROR_NO_SPACE;
        n->log->floor = t->seq;
    }
    struct watch *w = f->watch;
    if (w) {
        clear(w);
    } else {
        w = node_alloc(t, sizeof *w);
        if (!w)
            return NODE_ERROR_NO_SPACE;
        w->session = s;
        w->node = n;
        w->fid = f->id;
        w->next_of_node = n->watches;
        n->watches = w;
        w->next_of_session = s->watches;
        s->watches = w;
        s->watch_count++;
        f->watch = w;
    }
    *seq = t->seq;
    if (!since)
        return NODE_OK;
    if (since < n->log->floor) {
        push(w, t->seq, NODE_CHANGE_KIND_OVERFLOW, "", 0);
        return NODE_OK;
    }
    for (uint32_t i = 0; i < n->log->count; i++) {
        const struct change *c = &n->log->entry[(n->log->first + i) % NODETREE_WATCH_LOG];
        if (c->seq > since)
            push(w, c->seq, c->kind, c->name, c->name_size);
    }
    return NODE_OK;
}

void node_unwatch(struct fid *f)
{
    struct watch *w = f->watch;
    if (!w)
        return;
    struct watch **at = &w->node->watches;
    while (*at != w)
        at = &(*at)->next_of_node;
    *at = w->next_of_node;
    at = &w->session->watches;
    while (*at != w)
        at = &(*at)->next_of_session;
    *at = w->next_of_session;
    w->session->watch_count--;
    clear(w);
    node_free(w->session->tree, w);
    f->watch = nullptr;
}

// The first watch with something unsent, and the link to it.
static struct watch **pending(struct nodetree_session *s)
{
    struct watch **at = &s->watches;
    while (*at && !(*at)->count)
        at = &(*at)->next_of_session;
    return at;
}

bool nodetree_session_next(struct nodetree_session *s, struct node_changed_event *event)
{
    struct watch *w = *pending(s);
    if (!w)
        return false;
    const struct change *c = &w->entry[w->first];
    *event = (struct node_changed_event){
        .fid = w->fid,
        .seq = c->seq,
        .kind = c->kind,
        .name = {c->name_size, c->name ? c->name : ""},
    };
    return true;
}

void nodetree_session_taken(struct nodetree_session *s)
{
    struct watch **at = pending(s), *w = *at;
    if (!w)
        return;
    node_free(s->tree, w->entry[w->first].name);
    w->first = (w->first + 1) % NODETREE_EVENT_QUEUE;
    w->count--;
    // To the back, so that one busy watch does not keep the others waiting.
    *at = w->next_of_session;
    w->next_of_session = nullptr;
    while (*at)
        at = &(*at)->next_of_session;
    *at = w;
}

bool nodetree_session_event(struct nodetree_session *s, struct wire_message *m)
{
    struct node_changed_event event;
    if (!nodetree_session_next(s, &event) || node_changed_encode(m, &event) != WIRE_OK)
        return false;
    nodetree_session_taken(s);
    return true;
}
