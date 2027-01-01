// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <string.h>
#include <gatepolicy/gatepolicy.h>

static void fill(struct gp_peer *p, unsigned at, bool confirmed, uint8_t roles, uint64_t source,
                 uint64_t order)
{
    p[at] = (struct gp_peer){true, confirmed, roles, source, order};
}

static void test_eviction(void)
{
    struct gp_peer p[GP_SLOTS] = {};
    CHECK(gp_evict(p, GP_SLOTS, 1) == -1);
    for (unsigned i = 0; i < GP_PER_SOURCE; i++)
        fill(p, i, false, 0, 1, 10 - i);
    // The source's own oldest; another source takes nobody's place yet.
    CHECK(gp_evict(p, GP_SLOTS, 1) == GP_PER_SOURCE - 1);
    CHECK(gp_evict(p, GP_SLOTS, 2) == -1);
    for (unsigned i = GP_PER_SOURCE; i < GP_UNCONFIRMED; i++)
        fill(p, i, false, 0, 2 + i, 100 + i);
    p[6].order = 1;
    CHECK(gp_evict(p, GP_SLOTS, 99) == 6); // the oldest of all
    CHECK(gp_evict(p, GP_SLOTS, 1) == 3);  // still its own
    p[3].confirmed = true;                 // a confirmed one is no one's to drop
    CHECK(gp_evict(p, GP_SLOTS, 1) == -1);
}

static void test_confirmed(void)
{
    struct gp_peer p[GP_SLOTS] = {};
    for (unsigned i = 0; i < GP_CONFIRMED - 1; i++) {
        CHECK(gp_may_confirm(p, GP_SLOTS, GW_ROLE_TERMINAL));
        fill(p, i, true, GW_ROLE_TERMINAL, 1, i);
    }
    // The last is an admin's.
    CHECK(!gp_may_confirm(p, GP_SLOTS, GW_ROLE_TERMINAL));
    CHECK(gp_may_confirm(p, GP_SLOTS, GW_ROLE_ADMIN));
    fill(p, 7, true, GW_ROLE_ADMIN, 1, 7);
    CHECK(!gp_may_confirm(p, GP_SLOTS, GW_ROLE_ADMIN));
    // With an admin among them, terminals may have the other seven.
    p[0].used = false;
    CHECK(gp_may_confirm(p, GP_SLOTS, GW_ROLE_ADMIN));
    CHECK(gp_may_confirm(p, GP_SLOTS, GW_ROLE_TERMINAL));
}

static void test_source(void)
{
    uint64_t a = 0;
    CHECK(gp_source("10.0.2.2!5001\n", 14, &a) && a == UINT64_C(0xffff0a000202));
    // IPv6: a /64 is one source.
    uint64_t b = 0, c = 0;
    CHECK(gp_source("fe80::1!5001", 12, &a) && gp_source("fe80::ffff:2!7", 14, &b) && a == b);
    CHECK(gp_source("2001:db8:0:1::1!7", 17, &c) && c != a && c == UINT64_C(0x20010db800000001));
    CHECK(!gp_source("fe80::1::2!7", 12, &a) && !gp_source("fe80::1", 7, &a));
    CHECK(!gp_source("10.0.2!1", 8, &a));
    CHECK(!gp_source("10.0.2.256!1", 12, &a));
    CHECK(!gp_source("10.0.2.2", 8, &a));
    CHECK(!gp_source("", 0, &a));
}

static void test_refusals(void)
{
    struct gp_refusals r = {};
    CHECK(gp_refusals_deadline(&r) == GC_NEVER && !gp_refusals_due(&r, 0));
    gp_refused(&r);
    CHECK(gp_refusals_due(&r, 5) == 1);
    gp_refused(&r);
    gp_refused(&r);
    CHECK(!gp_refusals_due(&r, 6));
    CHECK(gp_refusals_deadline(&r) == 5 + GP_REFUSAL_PERIOD);
    CHECK(gp_refusals_due(&r, 5 + GP_REFUSAL_PERIOD) == 2);
}

static struct gp_trust_change ask(struct gw_trust *t, enum gc_op op, const char *key,
                                  const char *roles, const char *name)
{
    const struct gw_request r = {.count = op == GC_OP_TRUST ? 4 : 2,
                                 .word = {gc_op_info(op)->name, key, roles, name}};
    return gp_trust(t, op, &r);
}

static void test_trust(void)
{
    static const char a[] = "0101010101010101010101010101010101010101010101010101010101010101";
    static const char b[] = "0202020202020202020202020202020202020202020202020202020202020202";
    static struct gw_trust t;
    struct gp_trust_change c = ask(&t, GC_OP_TRUST, a, "admin", "one");
    CHECK(c.status == GP_OK && c.changed && !c.close && c.key[0] == 1);
    c = ask(&t, GC_OP_TRUST, a, "terminal", "one");
    CHECK(c.status == GP_BAD && !c.changed && !c.close); // the last admin
    c = ask(&t, GC_OP_UNTRUST, a, "", "");
    CHECK(c.status == GP_BAD && !c.changed);
    CHECK(ask(&t, GC_OP_TRUST, b, "terminal,admin", "two").status == GP_OK);
    c = ask(&t, GC_OP_TRUST, a, "terminal", "one");
    CHECK(c.status == GP_OK && c.close); // demoted: its connections go
    c = ask(&t, GC_OP_UNTRUST, a, "", "");
    CHECK(c.status == GP_OK && c.close && t.count == 1);
    CHECK(ask(&t, GC_OP_UNTRUST, a, "", "").status == GP_BAD);
    CHECK(ask(&t, GC_OP_TRUST, "zz", "admin", "x").status == GP_BAD);
    CHECK(ask(&t, GC_OP_TRUST, a, "root", "x").status == GP_BAD);
}

// Each operation with a terminal key (§7): what gate's table lets it do.
static void test_roles(void)
{
    for (unsigned op = 0; op < GC_OPS; op++) {
        bool reads = op == GC_OP_STATUS || op == GC_OP_LOG || op == GC_OP_PANIC_RECORD ||
                     op == GC_OP_EXPORT; // any listed key; the trees are read-only
        CHECK(gw_role_allows(GW_ROLE_TERMINAL, gc_op_info((enum gc_op)op)->role) == reads);
        CHECK(gw_role_allows(GW_ROLE_ADMIN, gc_op_info((enum gc_op)op)->role));
    }
}

int main(void)
{
    test_eviction();
    test_confirmed();
    test_source();
    test_refusals();
    test_trust();
    test_roles();
    return TEST_RESULT();
}
