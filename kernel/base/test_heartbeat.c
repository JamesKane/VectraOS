// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <kbase/heartbeat.h>
#include <handoff/watchdog.h>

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
    // Refreshed for the grace with none, then not: said at the full wait.
    heartbeat_init(true, S);
    CHECK(heartbeat_gate(S) == HEARTBEAT_OPEN);
    CHECK(heartbeat_gate(S + HEARTBEAT_GRACE_NS - 1) == HEARTBEAT_OPEN);
    // Said at once: the reset follows within two stages.
    CHECK(heartbeat_gate(S + HEARTBEAT_GRACE_NS) == HEARTBEAT_REFUSED);
    CHECK(heartbeat_gate(S + HEARTBEAT_GRACE_NS + S) == HEARTBEAT_CLOSED);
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
    CHECK(heartbeat_gate(HEARTBEAT_GRACE_NS) == HEARTBEAT_REFUSED);
    heartbeat_confirm();
    CHECK(boot_confirmed());
    CHECK(heartbeat_gate(1000 * S) == HEARTBEAT_OPEN);
    heartbeat_init(true, 0);
    CHECK(!boot_confirmed());
    // A warm boot is never committed, whatever is asked; the next boot may be.
    heartbeat_warm_boot();
    heartbeat_confirm();
    CHECK(!boot_confirmed());
    CHECK(heartbeat_gate(HEARTBEAT_GRACE_NS) == HEARTBEAT_REFUSED);
    heartbeat_init(true, 0);
    heartbeat_confirm();
    CHECK(boot_confirmed());
}

// The Sky1's counter: the offset's 32 bits are a stage of 4.29 s, and the grace
// and two of them end an unconfirmed boot by 30 s. A slow counter has its 15 s.
static void test_stages(void)
{
    const uint64_t ghz = UINT64_C(1000000000);
    CHECK(watchdog_stage_ticks(ghz) == UINT32_MAX);
    uint64_t two_ns = 2 * (uint64_t)watchdog_stage_ticks(ghz); // a tick is a ns
    CHECK(HEARTBEAT_GRACE_NS + two_ns <= 30 * S && HEARTBEAT_GRACE_NS + two_ns > 29 * S);
    CHECK(watchdog_stage_ticks(62500000) == 937500000);
}

int main(void)
{
    test_stages();
    test_confirmed();
    test_first();
    test_episodes();
    test_committed();
    // Muted, a beat counts for nothing.
    heartbeat_init(true, 0);
    heartbeat_mute();
    heartbeat_beat(HEARTBEAT_GRACE_NS - 1);
    CHECK(heartbeat_gate(HEARTBEAT_GRACE_NS) == HEARTBEAT_REFUSED);
    return TEST_RESULT();
}
