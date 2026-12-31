// SPDX-License-Identifier: BSD-2-Clause
#include <claim/provider.h>

static struct claim_server *server_of(const struct session *s)
{
    return s->server->config.ctx;
}

static struct claim *claim_of(struct session *s)
{
    return s->ctx;
}

static enum claim_kind kind_of(const struct session *s)
{
    return (enum claim_kind)(s->grant >> 32);
}

static uint32_t id_of(const struct session *s)
{
    return (uint32_t)s->grant;
}

unsigned claim_holders(const struct claim_server *s, enum claim_kind kind, uint32_t id,
                       unsigned *enabled)
{
    unsigned held = 0, on = 0;
    for (unsigned i = 0; i < CLAIM_SESSIONS; i++) {
        if (!s->session[i].cookie || s->session[i].grant != claim_cookie(kind, id))
            continue;
        held++;
        on += s->claim[i].enabled;
    }
    if (enabled)
        *enabled = on;
    return held;
}

// This claim's share of the power goes; the thing with it if it was the last.
static bool let_go(struct claim_server *s, struct session *session)
{
    struct claim *c = claim_of(session);
    if (!c->enabled)
        return true;
    // Whether any other has it on: a session that is ending is no longer
    // counted among the holders.
    bool other = false;
    for (unsigned i = 0; i < CLAIM_SESSIONS; i++)
        other |= &s->claim[i] != c && s->session[i].cookie &&
                 s->session[i].grant == session->grant && s->claim[i].enabled;
    if (!other && !s->hw->power(s->hw->ctx, id_of(session), false))
        return false;
    c->enabled = false;
    return true;
}

static void enable(void *ctx, struct claim_enable_responder *responder)
{
    struct session *session = ctx;
    struct claim_server *s = server_of(session);
    if (kind_of(session) != CLAIM_POWER) {
        claim_enable_fail(responder, CLAIM_ERROR_UNSUPPORTED);
        return;
    }
    // Asked of the hardware each time: it may be on by firmware, or off.
    if (!s->hw->power(s->hw->ctx, id_of(session), true)) {
        claim_enable_fail(responder, CLAIM_ERROR_UNAVAILABLE);
        return;
    }
    claim_of(session)->enabled = true;
    claim_enable_respond(responder);
}

static void disable(void *ctx, struct claim_disable_responder *responder)
{
    struct session *session = ctx;
    if (kind_of(session) != CLAIM_POWER)
        claim_disable_fail(responder, CLAIM_ERROR_UNSUPPORTED);
    else if (!let_go(server_of(session), session))
        claim_disable_fail(responder, CLAIM_ERROR_UNAVAILABLE);
    else
        claim_disable_respond(responder);
}

static void rate(void *ctx, struct claim_rate_responder *responder)
{
    struct session *session = ctx;
    const struct claim_hw *hw = server_of(session)->hw;
    if (kind_of(session) != CLAIM_CLOCK || !hw->rate) {
        claim_rate_fail(responder, CLAIM_ERROR_UNSUPPORTED);
        return;
    }
    claim_rate_respond(responder,
                       &(struct claim_rate_reply){.hz = hw->rate(hw->ctx, id_of(session))});
}

static void set_rate(void *ctx, const struct claim_set_rate_request *request,
                     struct claim_set_rate_responder *responder)
{
    struct session *session = ctx;
    struct claim_server *s = server_of(session);
    if (kind_of(session) != CLAIM_CLOCK || !s->hw->set_rate)
        claim_set_rate_fail(responder, CLAIM_ERROR_UNSUPPORTED);
    else if (claim_holders(s, CLAIM_CLOCK, id_of(session), nullptr) != 1)
        claim_set_rate_fail(responder, CLAIM_ERROR_BUSY);
    else if (!s->hw->set_rate(s->hw->ctx, id_of(session), request->hz))
        claim_set_rate_fail(responder, CLAIM_ERROR_RANGE);
    else
        claim_set_rate_respond(responder);
}

// 0, or why the reset line was not moved.
static enum claim_error line(const struct session *session, bool asserted)
{
    const struct claim_hw *hw = server_of(session)->hw;
    if (kind_of(session) != CLAIM_RESET || !hw->line)
        return CLAIM_ERROR_UNSUPPORTED;
    return hw->line(hw->ctx, id_of(session), asserted) ? (enum claim_error)0
                                                       : CLAIM_ERROR_UNAVAILABLE;
}

static void assert_line(void *ctx, struct claim_assert_line_responder *responder)
{
    enum claim_error e = line(ctx, true);
    if (e)
        claim_assert_line_fail(responder, e);
    else
        claim_assert_line_respond(responder);
}

static void deassert_line(void *ctx, struct claim_deassert_line_responder *responder)
{
    enum claim_error e = line(ctx, false);
    if (e)
        claim_deassert_line_fail(responder, e);
    else
        claim_deassert_line_respond(responder);
}

static void pulse(void *ctx, const struct claim_pulse_request *request,
                  struct claim_pulse_responder *responder)
{
    const struct session *session = ctx;
    const struct claim_hw *hw = server_of(session)->hw;
    if (request->us > CLAIM_PULSE_MAX_US) {
        claim_pulse_fail(responder, CLAIM_ERROR_RANGE);
        return;
    }
    enum claim_error e = line(session, true);
    if (!e) {
        hw->sleep_us(hw->ctx, request->us);
        e = line(session, false);
    }
    if (e)
        claim_pulse_fail(responder, e);
    else
        claim_pulse_respond(responder);
}

static const struct claim_server_ops ops = {
    .enable = enable,
    .disable = disable,
    .rate = rate,
    .set_rate = set_rate,
    .assert_line = assert_line,
    .deassert_line = deassert_line,
    .pulse = pulse,
};

static enum session_refusal on_attach(void *ctx, struct session *session)
{
    struct claim_server *s = ctx;
    // The unbadged endpoint names no thing.
    if (!s->hw->has(s->hw->ctx, kind_of(session), id_of(session)))
        return SESSION_NOT_GRANTED;
    struct claim *c = &s->claim[session - s->session];
    *c = (struct claim){};
    session->ctx = c;
    return 0;
}

static void on_end(void *ctx, struct session *session)
{
    struct claim_server *s = ctx;
    // A thing that will not go off stays counted as nobody's: on.
    if (session->ctx)
        (void)let_go(s, session);
    session->ctx = nullptr;
}

void claim_server_init(struct claim_server *s, struct handle self, struct handle endpoint,
                       const struct claim_hw *hw)
{
    *s = (struct claim_server){.hw = hw};
    session_server_init(&s->carriage,
                        &(struct session_server_config){.self = self,
                                                        .endpoint = endpoint,
                                                        .protocol = &claim_protocol,
                                                        .ops = &ops,
                                                        .ctx = s,
                                                        .on_attach = on_attach,
                                                        .on_end = on_end,
                                                        .per_grant = CLAIM_SESSIONS},
                        s->session, CLAIM_SESSIONS);
}
