// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <kbase/heartbeat.h>

#define S UINT64_C(1000000000)

static void test_confirmed(void)
{
    heartbeat_init(false, 0);
    CHECK(heartbeat_gate(0) == HEARTBEAT_OPEN);
    CHECK(heartbeat_gate(1000 * S) == HEARTBEAT_OPEN);
    heartbeat_beat(1000 * S);
    CHECK(heartbeat_gate(2000 * S) == HEARTBEAT_OPEN);
}

static void test_first(void)
{
    // Nothing refreshes before the first, which may take the two stages.
    heartbeat_init(true, S);
    CHECK(heartbeat_gate(S) == HEARTBEAT_CLOSED);
    CHECK(heartbeat_gate(S + HEARTBEAT_FIRST_NS - 1) == HEARTBEAT_CLOSED);
    CHECK(heartbeat_gate(S + HEARTBEAT_FIRST_NS) == HEARTBEAT_REFUSED);
    CHECK(heartbeat_gate(S + HEARTBEAT_FIRST_NS + S) == HEARTBEAT_CLOSED);
    heartbeat_beat(40 * S);
    CHECK(heartbeat_gate(40 * S) == HEARTBEAT_RESTORED);
    CHECK(heartbeat_gate(41 * S) == HEARTBEAT_OPEN);
}

static void test_episodes(void)
{
    heartbeat_init(true, 0);
    heartbeat_beat(0); // a beat at time 0 is one
    CHECK(heartbeat_gate(0) == HEARTBEAT_OPEN);
    CHECK(heartbeat_gate(HEARTBEAT_FRESH_NS) == HEARTBEAT_OPEN);
    CHECK(heartbeat_gate(HEARTBEAT_FRESH_NS + 1) == HEARTBEAT_REFUSED);
    CHECK(heartbeat_gate(8 * S) == HEARTBEAT_CLOSED);
    CHECK(heartbeat_gate(80 * S) == HEARTBEAT_CLOSED);
    heartbeat_beat(81 * S);
    CHECK(heartbeat_gate(81 * S) == HEARTBEAT_RESTORED);
    CHECK(heartbeat_gate(87 * S) == HEARTBEAT_REFUSED);
    heartbeat_beat(90 * S);
    // Sent on another core after the judge read the time.
    CHECK(heartbeat_gate(89 * S) == HEARTBEAT_RESTORED);
}

// Committed: open for good, however old the last beat.
static void test_committed(void)
{
    heartbeat_init(true, 0);
    CHECK(!boot_confirmed());
    CHECK(heartbeat_gate(HEARTBEAT_FIRST_NS) == HEARTBEAT_REFUSED);
    heartbeat_confirm();
    CHECK(boot_confirmed());
    CHECK(heartbeat_gate(1000 * S) == HEARTBEAT_OPEN);
    heartbeat_init(true, 0);
    CHECK(!boot_confirmed());
    // A warm boot is never committed, whatever is asked; the next boot may be.
    heartbeat_warm_boot();
    heartbeat_confirm();
    CHECK(!boot_confirmed());
    CHECK(heartbeat_gate(HEARTBEAT_FIRST_NS) == HEARTBEAT_REFUSED);
    heartbeat_init(true, 0);
    heartbeat_confirm();
    CHECK(boot_confirmed());
}

int main(void)
{
    test_confirmed();
    test_first();
    test_episodes();
    test_committed();
    return TEST_RESULT();
}
