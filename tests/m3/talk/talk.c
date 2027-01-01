// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <talk/server.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

static struct talk_server *server_of(void *ctx)
{
    return ((struct session *)ctx)->server->config.ctx;
}

static void echo(void *ctx, const struct talk_echo_request *request,
                 struct talk_echo_responder *responder)
{
    (void)ctx;
    struct talk_echo_reply reply = {.bytes = request->bytes};
    talk_echo_respond(responder, &reply);
}

static void waiting_gone(struct session_held *h)
{
    struct talk_waiting *w = (struct talk_waiting *)h;
    w->used = false;
    w->server->counts.held--;
    w->server->counts.gone++;
}

static void wait_for(void *ctx, const struct talk_wait_request *request,
                     struct talk_wait_responder *responder)
{
    struct talk_server *t = server_of(ctx);
    for (unsigned i = 0; i < TALK_HELD; i++) {
        struct talk_waiting *w = &t->waiting[i];
        if (w->used)
            continue;
        *w = (struct talk_waiting){.server = t, .number = request->number, .used = true};
        session_hold(ctx, &w->held, &responder->base, waiting_gone);
        t->counts.held++;
        t->counts.waits++;
        return;
    }
    talk_wait_fail(responder, TALK_ERROR_REFUSED);
}

static void release(void *ctx, const struct talk_release_request *request,
                    struct talk_release_responder *responder)
{
    struct talk_server *t = server_of(ctx);
    for (unsigned i = 0; i < TALK_HELD; i++) {
        struct talk_waiting *w = &t->waiting[i];
        if (!w->used || w->number != request->number)
            continue;
        struct talk_wait_responder held = {session_unhold(&w->held)};
        talk_wait_respond(&held, &(struct talk_wait_reply){.number = w->number});
        w->used = false;
        t->counts.held--;
    }
    talk_release_respond(responder);
}

static void pass(void *ctx, const struct talk_pass_request *request, struct wire_handles *handles,
                 struct talk_pass_responder *responder)
{
    (void)ctx;
    struct wire_handles out = {};
    struct talk_pass_reply reply = {.thing = wire_put(&out, wire_take(handles, request->thing))};
    talk_pass_respond(responder, &reply, &out);
}

static void post(void *ctx, const struct talk_post_request *request,
                 struct talk_post_responder *responder)
{
    for (uint32_t i = 0; i < request->edges && i < 1000; i++)
        session_post(ctx, &talk_events[0], &(struct talk_tick_event){.number = i}, i);
    for (uint32_t i = 0; i < request->states && i < 1000; i++)
        session_post_state(ctx, 0, &talk_events[1], &(struct talk_level_event){.value = i}, i);
    talk_post_respond(responder);
}

static void quit(void *ctx, struct talk_quit_responder *responder)
{
    talk_quit_respond(responder);
    session_end(ctx);
}

static void counts(void *ctx, struct talk_counts_responder *responder)
{
    struct talk_server *t = server_of(ctx);
    talk_counts_respond(responder, &(struct talk_counts_reply){.counts = t->counts});
}

static void note(void *ctx, const struct talk_note_request *request)
{
    (void)request;
    server_of(ctx)->counts.notes++;
}

static const struct talk_server_ops ops = {
    .echo = echo,
    .wait = wait_for,
    .release = release,
    .pass = pass,
    .post = post,
    .quit = quit,
    .counts = counts,
    .note = note,
};

static enum session_refusal on_attach(void *ctx, struct session *s)
{
    struct talk_server *t = ctx;
    session_flush(s, &t->early);
    return 0;
}

static void on_end(void *ctx, struct session *s)
{
    (void)s;
    ((struct talk_server *)ctx)->counts.sessions++;
}

void talk_server_init(struct talk_server *t, struct handle self, struct handle endpoint)
{
    memset(t->waiting, 0, sizeof t->waiting);
    t->counts = (struct talk_tally){};
    t->early.count = 0;
    t->early.lost = false;
    session_server_init(&t->carriage,
                        &(struct session_server_config){.self = self,
                                                        .endpoint = endpoint,
                                                        .protocol = &talk_protocol,
                                                        .ops = &ops,
                                                        .ctx = t,
                                                        .on_attach = on_attach,
                                                        .on_end = on_end},
                        t->session, TALK_SESSIONS);
}

void talk_server_early(struct talk_server *t, uint32_t number)
{
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    if (!talk_tick_encode(&m, &(struct talk_tick_event){.number = number}))
        queue_backlog_post_edge(&t->early, m.data, m.size, 0);
}
