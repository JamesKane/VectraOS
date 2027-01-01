// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <gatepolicy/gatepolicy.h>

int gp_evict(const struct gp_peer *peer, unsigned count, uint32_t source)
{
    unsigned all = 0, same = 0;
    int oldest = -1, oldest_same = -1;
    for (unsigned i = 0; i < count; i++) {
        const struct gp_peer *p = &peer[i];
        if (!p->used || p->confirmed)
            continue;
        all++;
        if (oldest < 0 || p->order < peer[oldest].order)
            oldest = (int)i;
        if (p->source != source)
            continue;
        same++;
        if (oldest_same < 0 || p->order < peer[oldest_same].order)
            oldest_same = (int)i;
    }
    if (same >= GP_PER_SOURCE)
        return oldest_same;
    return all >= GP_UNCONFIRMED ? oldest : -1;
}

bool gp_may_confirm(const struct gp_peer *peer, unsigned count, unsigned roles)
{
    unsigned all = 0, plain = 0;
    for (unsigned i = 0; i < count; i++) {
        if (!peer[i].used || !peer[i].confirmed)
            continue;
        all++;
        plain += !gw_role_allows(peer[i].roles, GW_ROLE_ADMIN);
    }
    if (all >= GP_CONFIRMED)
        return false;
    return gw_role_allows(roles, GW_ROLE_ADMIN) || plain < GP_CONFIRMED - 1;
}

bool gp_source(const char *text, size_t n, uint32_t *address)
{
    uint32_t a = 0;
    size_t at = 0;
    for (unsigned part = 0; part < 4; part++) {
        uint32_t v = 0;
        size_t digits = 0;
        while (at < n && text[at] >= '0' && text[at] <= '9' && digits < 4) {
            v = v * 10 + (uint32_t)(text[at++] - '0');
            digits++;
        }
        if (!digits || v > 255 || at >= n || text[at++] != (part < 3 ? '.' : '!'))
            return false;
        a = a << 8 | v;
    }
    *address = a;
    return true;
}

void gp_refused(struct gp_refusals *r)
{
    if (r->count < UINT32_MAX)
        r->count++;
}

uint32_t gp_refusals_due(struct gp_refusals *r, uint64_t now)
{
    if (!r->count || now < r->next)
        return 0;
    uint32_t n = r->count;
    r->count = 0;
    r->next = now + GP_REFUSAL_PERIOD;
    return n;
}

uint64_t gp_refusals_deadline(const struct gp_refusals *r)
{
    return r->count ? r->next : GC_NEVER;
}

static struct gp_trust_change said(enum gp_status status, const char *text)
{
    return (struct gp_trust_change){.status = status, .text = text};
}

static struct gp_trust_change result(enum gw_trust_result r)
{
    static const char *const text[] = {
        [GW_TRUST_OK] = "done",
        [GW_TRUST_BAD] = "bad roles or name",
        [GW_TRUST_FULL] = "the list is full",
        [GW_TRUST_UNKNOWN] = "no such key",
        [GW_TRUST_LAST_ADMIN] = "that would leave no admin",
    };
    return said(r == GW_TRUST_OK ? GP_OK : GP_BAD, text[r]);
}

struct gp_trust_change gp_trust(struct gw_trust *t, enum gc_op op, const struct gw_request *r)
{
    uint8_t key[NOISE_KEY];
    if (!gw_key_parse(r->word[1], strlen(r->word[1]), key))
        return said(GP_BAD, "a key is 64 hex digits");
    struct gp_trust_change c;
    if (op == GC_OP_TRUST) {
        unsigned roles = gw_roles_parse(r->word[2], strlen(r->word[2])), lost = 0;
        c = result(gw_trust_set(t, key, roles, r->word[3], &lost));
        c.close = c.status == GP_OK && lost;
    } else {
        c = result(gw_trust_remove(t, key));
        c.close = c.status == GP_OK;
    }
    c.changed = c.status == GP_OK;
    if (c.changed)
        memcpy(c.key, key, NOISE_KEY);
    return c;
}
