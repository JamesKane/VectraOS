// SPDX-License-Identifier: BSD-2-Clause
#include <textrec/textrec.h>
#include "internal.h"

// ---- the heap ----

static void *alloc(void *ctx, size_t size)
{
    (void)ctx;
    return vx_alloc(size);
}

static void release(void *ctx, void *p)
{
    (void)ctx;
    vx_free(p);
}

const struct nodetree_heap nodeserve_heap = {.alloc = alloc, .free = release};

// ---- held calls (system §3.3) ----

// The tree's record of a call the carriage looks after.
struct held {
    struct session_held held; // first: the carriage's gone names it
    struct nodetree_batch *batch;
};

// The session hears of CALL_GONE and of its own end, drops the call and tells
// the tree here. It does not touch the record afterwards: the tree frees it.
static void held_gone(struct session_held *h)
{
    nodetree_held_gone(((struct held *)h)->batch);
}

static void hold(void *ctx, void *record, struct wire_responder *r, struct nodetree_batch *batch)
{
    struct held *held = record;
    held->batch = batch;
    session_hold(ctx, &held->held, r, held_gone);
}

static struct wire_responder unhold(void *ctx, void *record)
{
    (void)ctx;
    return session_unhold(&((struct held *)record)->held);
}

static const struct nodetree_holder holder = {
    .size = sizeof(struct held), .hold = hold, .unhold = unhold};

// ---- events ----

static struct nodeserve *server_of(const struct session *s)
{
    return s->server->config.ctx;
}

// A reader that is behind is told so by the queue's `lost` record, which the
// client takes as overflow on everything it watches (system §4.6).
static void flush(struct dispatch_timer *t)
{
    struct nodeserve *n = (struct nodeserve *)((char *)t - offsetof(struct nodeserve, flush));
    for (uint32_t i = 0; i < n->carriage.sessions; i++) {
        struct session *s = &n->session[i];
        struct node_changed_event event;
        while (s->cookie && s->ctx && nodetree_session_next(s->ctx, &event)) {
            session_post(s, &node_events[0], &event, 0);
            nodetree_session_taken(s->ctx);
        }
    }
}

// In the middle of a batch, perhaps: post after it, from the loop.
static void events_pending(void *ctx)
{
    struct nodeserve *n = server_of(ctx);
    dispatch_timer_arm(n->config.dispatcher, &n->flush, 0, 0, flush);
}

// ---- the protocol ----

static void batch(void *ctx, const struct node_batch_request *request,
                  struct node_batch_responder *responder)
{
    struct session *s = ctx;
    nodetree_session_set_reply_max(s->ctx, session_reply_room(&responder->base));
    nodetree_ops.batch(s->ctx, request, responder);
}

static void attach_ring(void *ctx, const struct node_attach_ring_request *request,
                        struct wire_handles *handles, struct node_attach_ring_responder *responder)
{
    nodeserve_attach_ring(server_of(ctx), ctx, request, handles, responder);
}

static void memory(void *ctx, const struct node_memory_request *request,
                   struct node_memory_responder *responder)
{
    nodetree_ops.memory(((struct session *)ctx)->ctx, request, responder);
}

static void post(void *ctx, const struct node_post_request *request, struct wire_handles *handles,
                 struct node_post_responder *responder)
{
    nodetree_ops.post(((struct session *)ctx)->ctx, request, handles, responder);
}

static const struct node_server_ops ops = {
    .batch = batch,
    .attach_ring = attach_ring,
    .memory = memory,
    .post = post,
};

// ---- sessions ----

static struct nodeserve_grant *find(struct nodeserve *n, uint64_t cookie)
{
    for (uint32_t i = 0; i < n->grants; i++) {
        if (n->grant[i].cookie == cookie)
            return &n->grant[i];
    }
    return nullptr;
}

static enum session_refusal on_attach(void *ctx, struct session *s)
{
    struct nodeserve *n = ctx;
    struct treenode *root = nodetree_root(n->config.tree);
    uint32_t rights = NODE_RIGHTS_READ | NODE_RIGHTS_WRITE | NODE_RIGHTS_CREATE |
                      NODE_RIGHTS_REMOVE | NODE_RIGHTS_EXEC | NODE_RIGHTS_ATTACH;
    if (s->grant) {
        const struct nodeserve_grant *g = find(n, s->grant);
        if (!g)
            return SESSION_NOT_GRANTED;
        root = nodetree_at(n->config.tree, g->path);
        rights = g->rights;
        if (!root) // the granted directory is not in the tree now
            return SESSION_NOT_GRANTED;
    }
    const struct nodetree_session_config config = {.rights = rights,
                                                   .grant = s->grant,
                                                   .events_pending = events_pending,
                                                   .ctx = s,
                                                   .holder = &holder,
                                                   .holder_ctx = s};
    s->ctx = nodetree_session_new(n->config.tree, root, &config);
    return s->ctx ? 0 : SESSION_NO_ROOM;
}

static void on_end(void *ctx, struct session *s)
{
    (void)ctx;
    if (s->ctx)
        nodetree_session_end(s->ctx);
    s->ctx = nullptr;
}

enum vx_status nodeserve_start(struct nodeserve *n, const struct nodeserve_config *config)
{
    n->config = *config;
    n->grant = nullptr;
    n->grants = n->grant_capacity = 0;
    n->flush = (struct dispatch_timer){};
    memset(n->ring, 0, sizeof n->ring);
    n->scratch = nullptr;
    uint32_t sessions = config->sessions ? config->sessions : NODESERVE_SESSIONS;
    n->session = vx_alloc(sessions * sizeof *n->session);
    if (!n->session)
        return VX_NO_MEMORY;
    session_server_init(&n->carriage,
                        &(struct session_server_config){.self = config->self,
                                                        .endpoint = config->endpoint,
                                                        .protocol = &node_protocol,
                                                        .ops = &ops,
                                                        .ctx = n,
                                                        .on_attach = on_attach,
                                                        .on_end = on_end,
                                                        .per_grant = config->per_grant
                                                                         ? config->per_grant
                                                                         : NODESERVE_PER_GRANT},
                        n->session, sessions);
    int id = dispatch_server(config->dispatcher, &n->carriage);
    if (id < 0) {
        vx_free(n->session);
        n->session = nullptr;
        return (enum vx_status) - id;
    }
    n->source = id;
    return VX_OK;
}

void nodeserve_close(struct nodeserve *n)
{
    session_server_close(&n->carriage);
    dispatch_timer_cancel(n->config.dispatcher, &n->flush);
    for (uint32_t i = 0; i < n->grants; i++) {
        vx_free(n->grant[i].path);
        vx_free(n->grant[i].words);
    }
    vx_free(n->grant);
    vx_free(n->session);
    vx_free(n->scratch); // the rings went with their sessions
    n->scratch = nullptr;
    n->grant = nullptr;
    n->session = nullptr;
    n->grants = n->grant_capacity = 0;
}

enum vx_status nodeserve_grant(struct nodeserve *n, uint64_t cookie, const char *path,
                               uint32_t rights)
{
    if (!cookie || cookie & SESSION_COOKIE)
        return VX_INVALID;
    size_t length = strlen(path);
    char *copy = vx_alloc(length + 1);
    if (!copy)
        return VX_NO_MEMORY;
    memcpy(copy, path, length + 1);
    struct nodeserve_grant *g = find(n, cookie);
    if (!g) {
        if (n->grants == NODESERVE_GRANTS) {
            vx_free(copy);
            return VX_LIMIT;
        }
        if (n->grants == n->grant_capacity) {
            uint32_t more = n->grant_capacity ? n->grant_capacity * 2 : 16;
            struct nodeserve_grant *table = vx_alloc(more * sizeof *table);
            if (!table) {
                vx_free(copy);
                return VX_NO_MEMORY;
            }
            if (n->grants)
                memcpy(table, n->grant, n->grants * sizeof *table);
            vx_free(n->grant);
            n->grant = table;
            n->grant_capacity = more;
        }
        g = &n->grant[n->grants++];
        *g = (struct nodeserve_grant){.cookie = cookie};
    }
    vx_free(g->path);
    vx_free(g->words);
    g->path = copy;
    g->rights = rights;
    g->words = nullptr;
    g->words_length = 0;
    return VX_OK;
}

void nodeserve_revoke(struct nodeserve *n, uint64_t cookie)
{
    struct nodeserve_grant *g = find(n, cookie);
    if (!g)
        return;
    vx_free(g->path);
    vx_free(g->words);
    *g = n->grant[--n->grants];
    for (uint32_t i = 0; i < n->carriage.sessions; i++) {
        if (n->session[i].cookie && n->session[i].grant == cookie)
            session_end(&n->session[i]);
    }
}

const char *nodeserve_word(const struct nodeserve *n, const struct nodetree_session *s, size_t *at)
{
    uint64_t cookie = s ? nodetree_session_grant(s) : 0;
    for (uint32_t i = 0; cookie && i < n->grants; i++) {
        const struct nodeserve_grant *g = &n->grant[i];
        if (g->cookie != cookie)
            continue;
        if (*at >= g->words_length)
            return nullptr;
        const char *word = g->words + *at;
        *at += strlen(word) + 1;
        return word;
    }
    return nullptr;
}

bool nodeserve_has_word(const struct nodeserve *n, const struct nodetree_session *s,
                        const char *word)
{
    size_t at = 0;
    const char *have;
    while ((have = nodeserve_word(n, s, &at))) {
        if (strlen(have) == strlen(word) && !memcmp(have, word, strlen(word)))
            return true;
    }
    return false;
}

// ---- the launcher's lines ----

// The next word of the line, or nothing. *at moves past it.
static size_t word(const char *text, size_t n, size_t *at, const char **out)
{
    while (*at < n && text[*at] == ' ')
        ++*at;
    *out = text + *at;
    size_t from = *at;
    while (*at < n && text[*at] != ' ')
        ++*at;
    return *at - from;
}

static bool number(const char *s, size_t n, uint64_t *out)
{
    uint64_t v = 0;
    for (size_t i = 0; i < n; i++) {
        if (s[i] < '0' || s[i] > '9' || v > UINT64_MAX / 10 - 1)
            return false;
        v = v * 10 + (uint64_t)(s[i] - '0');
    }
    *out = v;
    return n > 0;
}

// The rest of a grant line: words as textrec writes them, into out, each with
// its NUL. False: a quote left open, a NUL in a word, or too many bytes.
static bool words_of(const char *text, size_t n, char out[NODESERVE_WORDS], uint32_t *length)
{
    // A quoted word is at most about twice its bytes.
    char scratch[3 * NODESERVE_WORDS];
    *length = 0;
    if (n >= sizeof scratch)
        return false;
    struct textrec r;
    textrec_open(&r, text, n, scratch);
    if (textrec_line(&r) != TEXTREC_OK)
        return true;
    for (;;) {
        struct textrec_word w;
        enum textrec_status status = textrec_next(&r, &w);
        if (status == TEXTREC_END)
            break;
        if (status != TEXTREC_OK || strlen(w.text) != w.length ||
            w.length >= NODESERVE_WORDS - *length)
            return false;
        memcpy(out + *length, w.text, w.length + 1);
        *length += (uint32_t)w.length + 1;
    }
    return textrec_line(&r) == TEXTREC_END; // one line
}

static bool rights_of(const char *s, size_t n, uint32_t *out)
{
    static const char letters[] = "rwcdxa"; // in the order of node.Rights
    *out = 0;
    for (size_t i = 0; i < n; i++) {
        uint32_t k = 0;
        while (k < sizeof letters - 1 && letters[k] != s[i])
            k++;
        if (k == sizeof letters - 1)
            return false;
        *out |= 1u << k;
    }
    return n > 0;
}

enum node_error nodeserve_command(struct nodeserve *n, const char *text, size_t length)
{
    size_t at = 0;
    const char *verb, *id, *letters, *path;
    size_t verb_n = word(text, length, &at, &verb);
    bool grant = verb_n == 5 && !memcmp(verb, "grant", 5);
    bool revoke = verb_n == 6 && !memcmp(verb, "revoke", 6);
    if (!grant && !revoke)
        return NODE_ERROR_UNSUPPORTED;
    size_t id_n = word(text, length, &at, &id);
    uint64_t cookie;
    if (!number(id, id_n, &cookie))
        return NODE_ERROR_INVALID;
    if (revoke) {
        if (at != length)
            return NODE_ERROR_INVALID;
        nodeserve_revoke(n, cookie);
        return NODE_OK;
    }
    size_t letters_n = word(text, length, &at, &letters);
    size_t path_n = word(text, length, &at, &path);
    uint32_t rights, words_length;
    char where[512], words[NODESERVE_WORDS];
    if (!rights_of(letters, letters_n, &rights) || !path_n || path_n >= sizeof where ||
        !words_of(text + at, length - at, words, &words_length))
        return NODE_ERROR_INVALID;
    memcpy(where, path, path_n);
    where[path_n] = '\0';
    if (!nodetree_at(n->config.tree, where))
        return NODE_ERROR_NOT_FOUND;
    char *kept = words_length ? vx_alloc(words_length) : nullptr;
    if (words_length && !kept)
        return NODE_ERROR_NO_SPACE;
    enum vx_status status = nodeserve_grant(n, cookie, where, rights);
    if (status == VX_OK && kept) {
        struct nodeserve_grant *g = find(n, cookie);
        memcpy(kept, words, words_length);
        g->words = kept;
        g->words_length = words_length;
    } else {
        vx_free(kept);
    }
    return status == VX_OK        ? NODE_OK
           : status == VX_INVALID ? NODE_ERROR_INVALID
                                  : NODE_ERROR_NO_SPACE;
}
