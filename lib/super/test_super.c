// SPDX-License-Identifier: BSD-2-Clause
#include <stdio.h>
#include <string.h>
#include <rt/test.h>
#include <super/super.h>

#define MS (SUPER_SECOND / 1000)

static struct super s;
static uint64_t now;

// What has been asked of us since the last check, as text: "start a; probe a;".
static const char *actions(void)
{
    static char out[2048];
    static const char *const kinds[] = {"start", "probe", "kill",  "release",     "hold", "ping",
                                        "beat",  "write", "reset", "launch-done", "down", "log"};
    static const char *const logs[] = {"-",      "silent", "silent-kill",  "ended",
                                       "failed", "retry",  "kill-refused", "late"};
    size_t n = 0;
    out[0] = '\0';
    struct super_action a;
    while (super_next(&s, &a)) {
        n += (size_t)snprintf(out + n, sizeof out - n, "%s", kinds[a.kind]);
        if (a.kind == SUPER_ACT_LOG)
            n += (size_t)snprintf(out + n, sizeof out - n, " %s", logs[a.log]);
        if (a.unit >= 0)
            n += (size_t)snprintf(out + n, sizeof out - n, " %c", 'a' + a.unit);
        if (a.kind == SUPER_ACT_LAUNCH_DONE)
            n += (size_t)snprintf(out + n, sizeof out - n, " %u", (unsigned)a.code);
        n += (size_t)snprintf(out + n, sizeof out - n, "; ");
    }
    return out;
}

#define EXPECT(text)                                                                               \
    do {                                                                                           \
        const char *got = actions();                                                               \
        if (strcmp(got, text)) {                                                                   \
            fprintf(stderr, "%s:%d: got \"%s\"\n", __FILE__, __LINE__, got);                       \
            vx_test_failures++;                                                                    \
        }                                                                                          \
    } while (0)

static void drop(void)
{
    actions();
}

static void reset(void)
{
    super_init(&s);
    now = SUPER_SECOND;
}

static int add(unsigned flags, enum super_restart restart, const struct super_dep *deps,
               unsigned count)
{
    return super_add(&s, &(struct super_unit_config){
                             .restart = restart, .flags = flags, .deps = deps, .dep_count = count});
}

static uint32_t inst(int u)
{
    return s.unit[u].instance;
}

static void started(int u)
{
    super_started(&s, now, u, inst(u), SUPER_START_OK);
}

static void answered(int u)
{
    super_answered(&s, now, u, inst(u));
}

static void ends(int u, uint64_t code, enum super_cause cause)
{
    super_ended(&s, now, u, inst(u), code, cause);
}

static void up(int u)
{
    started(u);
    answered(u);
}

static void advance(uint64_t by)
{
    now += by;
    super_tick(&s, now);
}

static const struct super_dep on_a[] = {{0, false}};
static const struct super_dep on_b[] = {{1, false}};
static const struct super_dep maybe_a[] = {{0, true}};

// Dependents start once their dependencies answer, not when they are started.
static void test_order_and_ready(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ALWAYS, nullptr, 0);
    int b = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, on_a, 1);
    int c = add(0, SUPER_RESTART_NEVER, on_b, 1);
    super_boot(&s, now);
    EXPECT("start a; ");
    CHECK(s.unit[b].state == SUPER_ABSENT && s.unit[a].state == SUPER_STARTING);
    started(a);
    EXPECT("probe a; ");
    CHECK(s.unit[a].state == SUPER_STARTING);
    answered(a);
    EXPECT("start b; ");
    CHECK(s.unit[a].state == SUPER_RUNNING);
    up(b);
    EXPECT("probe b; start c; ");
    started(c); // exports nothing: ready once started
    EXPECT("");
    CHECK(s.unit[c].state == SUPER_RUNNING);
}

// Its death ends the wait too.
static void test_death_ends_the_wait(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(0, SUPER_RESTART_NEVER, on_a, 1);
    super_boot(&s, now);
    drop();
    ends(a, 1, SUPER_EXIT);
    EXPECT("release a; hold a; log ended a; start b; ");
    CHECK(s.unit[a].state == SUPER_EXITED && s.unit[b].state == SUPER_STARTING);
}

static void test_instances(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    ends(a, 0, SUPER_EXIT);
    advance(SUPER_SECOND);
    drop();
    CHECK(inst(a) == 2);
    // News of the first instance is ignored.
    super_ended(&s, now, a, 1, 7, SUPER_FAULT);
    super_answered(&s, now, a, 1);
    super_started(&s, now, a, 1, SUPER_START_FAILED);
    super_faulted(&s, now, a, 1);
    EXPECT("");
    CHECK(s.unit[a].state == SUPER_STARTING);
    // And so is news of an instance already over.
    ends(a, 0, SUPER_EXIT);
    drop();
    ends(a, 0, SUPER_EXIT);
    EXPECT("");
    super_ended(&s, now, 99, 1, 0, SUPER_EXIT);
    EXPECT("");
}

static void test_silent(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ON_FAILURE, nullptr, 0);
    int b = add(0, SUPER_RESTART_NEVER, on_a, 1);
    int c = add(0, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    EXPECT("start a; start c; "); // only its users are held
    started(a);
    started(c);
    drop();
    CHECK(super_next_deadline(&s) == now + SUPER_SILENT_LOG);
    advance(SUPER_SILENT_LOG);
    EXPECT("log silent a; ");
    advance(SUPER_SECOND);
    EXPECT(""); // once
    CHECK(super_next_deadline(&s) == s.unit[a].silent_at);
    advance(SUPER_SILENT_KILL);
    EXPECT("log silent-kill a; kill a; ");
    advance(SUPER_SECOND);
    EXPECT("");
    answered(a); // too late
    CHECK(s.unit[a].state == SUPER_STARTING);
    ends(a, 0, SUPER_KILLED);
    EXPECT("release a; hold a; log ended a; start b; "); // then the policy applies
    CHECK(s.unit[a].pending);
    started(b);
    // The next instance is not logged silent again.
    advance(SUPER_SECOND);
    EXPECT("start a; ");
    started(a);
    drop();
    advance(SUPER_SILENT_LOG);
    EXPECT("");
    // Nor is one with no users, silent or not.
    reset();
    a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    started(a);
    drop();
    advance(SUPER_SILENT_LOG);
    EXPECT("");
}

static void test_policy(void)
{
    static const struct {
        enum super_restart restart;
        uint64_t code;
        enum super_cause cause;
        bool again;
    } cases[] = {
        {SUPER_RESTART_NEVER, 1, SUPER_FAULT, false},
        {SUPER_RESTART_ON_FAILURE, 0, SUPER_EXIT, false},
        {SUPER_RESTART_ON_FAILURE, 1, SUPER_EXIT, true},
        {SUPER_RESTART_ON_FAILURE, 0, SUPER_KILLED, true},
        {SUPER_RESTART_ON_FAILURE, SUPER_FAULT_CODE, SUPER_FAULT, true},
        {SUPER_RESTART_ALWAYS, 0, SUPER_EXIT, true},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        reset();
        int a = add(SUPER_EXPORTS, cases[i].restart, nullptr, 0);
        super_boot(&s, now);
        up(a);
        ends(a, cases[i].code, cases[i].cause);
        drop();
        advance(SUPER_SECOND);
        CHECK((s.unit[a].state == SUPER_STARTING) == cases[i].again);
        CHECK(s.unit[a].restarts == cases[i].again && s.unit[a].code == cases[i].code);
    }
}

static void test_backoff_and_limit(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    uint64_t wait = SUPER_BACKOFF_FIRST;
    for (unsigned i = 0; i < SUPER_RESTARTS; i++, wait *= 2) {
        ends(a, 1, SUPER_EXIT);
        CHECK(s.unit[a].state == SUPER_EXITED && super_next_deadline(&s) == now + wait);
        advance(wait - 1);
        CHECK(s.unit[a].state == SUPER_EXITED);
        advance(1);
        CHECK(s.unit[a].state == SUPER_STARTING);
        up(a);
        drop();
    }
    ends(a, 1, SUPER_EXIT); // the sixth
    EXPECT("release a; hold a; log ended a; log failed a; ");
    CHECK(s.unit[a].state == SUPER_FAILED && s.unit[a].restarts == SUPER_RESTARTS);
    CHECK(super_next_deadline(&s) == SUPER_NEVER);
    advance(SUPER_RESTART_WINDOW);
    EXPECT("");
    // Spread out, the restarts never end it.
    reset();
    a = add(0, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    for (unsigned i = 0; i < 20; i++) {
        started(a);
        ends(a, 1, SUPER_EXIT);
        CHECK(s.unit[a].state == SUPER_EXITED);
        advance(SUPER_RESTART_WINDOW / SUPER_RESTARTS + SUPER_SECOND);
        drop();
        CHECK(s.unit[a].state == SUPER_STARTING);
    }
}

static void test_commands(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    up(a);
    drop();
    CHECK(super_command(&s, now, 9, SUPER_CMD_KILL) == SUPER_NO_UNIT);
    CHECK(super_command(&s, now, a, SUPER_CMD_START) == SUPER_REFUSED);
    // A commanded restart ignores the policy and is not counted, however often.
    for (unsigned i = 0; i < 10; i++) {
        CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
        EXPECT("kill a; ");
        ends(a, 0, SUPER_KILLED);
        EXPECT("release a; hold a; log ended a; start a; ");
        up(a);
        drop();
    }
    CHECK(!s.unit[a].restarts && !s.unit[a].history_count);
    // kill leaves the policy to decide.
    CHECK(super_command(&s, now, a, SUPER_CMD_KILL) == SUPER_OK);
    ends(a, 0, SUPER_KILLED);
    drop();
    CHECK(s.unit[a].state == SUPER_EXITED && !s.unit[a].pending);
    CHECK(super_command(&s, now, a, SUPER_CMD_KILL) == SUPER_NOT_RUNNING);
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
    EXPECT("start a; ");

    // restart brings back a failed one, with a clean count.
    reset();
    a = add(0, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    for (unsigned i = 0; i <= SUPER_RESTARTS; i++) {
        started(a);
        ends(a, 1, SUPER_EXIT);
        advance(2 * SUPER_SECOND);
    }
    CHECK(s.unit[a].state == SUPER_FAILED);
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
    CHECK(s.unit[a].state == SUPER_STARTING && !s.unit[a].history_count);

    // An ended service is never restarted by policy.
    started(a);
    drop();
    CHECK(super_command(&s, now, a, SUPER_CMD_END) == SUPER_OK);
    EXPECT("kill a; ");
    ends(a, 0, SUPER_KILLED);
    advance(SUPER_RESTART_WINDOW);
    CHECK(s.unit[a].state == SUPER_EXITED);
    // Nor one ended while its restart was due.
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
    started(a);
    ends(a, 1, SUPER_EXIT);
    CHECK(s.unit[a].pending && super_command(&s, now, a, SUPER_CMD_END) == SUPER_OK);
    advance(SUPER_SECOND);
    CHECK(s.unit[a].state == SUPER_EXITED);
}

static void test_apps(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(SUPER_APP, SUPER_RESTART_ON_FAILURE, on_a, 1);
    super_boot(&s, now);
    EXPECT("start a; ");
    CHECK(s.unit[b].state == SUPER_STOPPED);
    CHECK(super_command(&s, now, b, SUPER_CMD_RESTART) == SUPER_NOT_RUNNING);
    CHECK(super_command(&s, now, b, SUPER_CMD_START) == SUPER_OK);
    EXPECT(""); // waits for a like any other
    CHECK(super_command(&s, now, b, SUPER_CMD_START) == SUPER_BUSY);
    up(a);
    EXPECT("probe a; start b; ");
    started(b);
    ends(b, 0, SUPER_EXIT);
    CHECK(s.unit[b].state == SUPER_STOPPED);
    CHECK(super_command(&s, now, b, SUPER_CMD_START) == SUPER_OK);
    started(b);
    ends(b, 1, SUPER_EXIT); // its policy is its own
    advance(SUPER_SECOND);
    CHECK(s.unit[b].state == SUPER_STARTING);
    started(b);
    CHECK(super_command(&s, now, b, SUPER_CMD_END) == SUPER_OK);
    ends(b, 0, SUPER_KILLED);
    CHECK(s.unit[b].state == SUPER_STOPPED);
    // Added after boot, as an install does.
    int c = add(SUPER_APP, SUPER_RESTART_NEVER, nullptr, 0);
    CHECK(c == 2 && s.unit[c].state == SUPER_STOPPED);
}

static void test_retry_when_a_dependency_is_ready(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(0, SUPER_RESTART_ON_FAILURE, on_a, 1);
    super_boot(&s, now);
    up(a);
    started(b);
    // a dies, and b with it, five restarts over.
    ends(a, 1, SUPER_EXIT);
    for (unsigned i = 0; i <= SUPER_RESTARTS; i++) {
        ends(b, 1, SUPER_EXIT);
        advance(2 * SUPER_SECOND);
        if (s.unit[b].state == SUPER_STARTING && i < SUPER_RESTARTS)
            started(b);
    }
    CHECK(s.unit[b].state == SUPER_FAILED && s.unit[b].blamed);
    drop();
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
    EXPECT("start a; ");
    up(a);
    EXPECT("probe a; log retry b; start b; ");
    CHECK(!s.unit[b].blamed && !s.unit[b].history_count);

    // A failure with everything up is the unit's own.
    for (unsigned i = 0; i <= SUPER_RESTARTS; i++) {
        started(b);
        ends(b, 1, SUPER_EXIT);
        advance(2 * SUPER_SECOND);
    }
    CHECK(s.unit[b].state == SUPER_FAILED && !s.unit[b].blamed);
    ends(a, 1, SUPER_EXIT);
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_OK);
    up(a);
    CHECK(s.unit[b].state == SUPER_FAILED);

    // A restart waits for a dependency that is starting again.
    reset();
    a = add(SUPER_EXPORTS, SUPER_RESTART_ALWAYS, nullptr, 0);
    b = add(0, SUPER_RESTART_ALWAYS, on_a, 1);
    super_boot(&s, now);
    up(a);
    started(b);
    ends(a, 1, SUPER_EXIT);
    ends(b, 1, SUPER_EXIT);
    advance(SUPER_SECOND);
    CHECK(s.unit[a].state == SUPER_STARTING && s.unit[b].state == SUPER_EXITED);
    up(a);
    CHECK(s.unit[b].state == SUPER_STARTING);

    // An optional dependency is waited for, and never to blame.
    reset();
    a = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    b = add(0, SUPER_RESTART_ALWAYS, maybe_a, 1);
    super_boot(&s, now);
    EXPECT("start a; ");
    ends(a, 1, SUPER_EXIT);
    started(b);
    ends(b, 1, SUPER_EXIT);
    CHECK(!s.unit[b].blamed);
}

static void test_start_failures(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ON_FAILURE, nullptr, 0);
    int b = add(0, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    drop();
    super_started(&s, now, a, 1, SUPER_START_FAILED);
    EXPECT("release a; hold a; log ended a; ");
    CHECK(s.unit[a].pending && s.unit[a].restarts == 1);
    super_started(&s, now, b, 1, SUPER_START_OTHER_SYSTEM);
    EXPECT("release b; log ended b; ");
    advance(SUPER_RESTART_WINDOW);
    CHECK(s.unit[b].state == SUPER_REBUILD);
    CHECK(!strcmp(super_state_name(s.unit[b].state), "rebuild"));
}

static void test_faults(void)
{
    reset();
    int a = add(SUPER_EXPORTS, SUPER_RESTART_ON_FAILURE, nullptr, 0);
    super_boot(&s, now);
    up(a);
    drop();
    super_faulted(&s, now, a, inst(a));
    struct super_action act;
    CHECK(super_next(&s, &act) && act.kind == SUPER_ACT_KILL && act.code == SUPER_FAULT_CODE);
    ends(a, SUPER_FAULT_CODE, SUPER_FAULT);
    advance(SUPER_SECOND);
    CHECK(s.unit[a].state == SUPER_STARTING);
}

static void test_hardware(void)
{
    const unsigned hw = SUPER_EXPORTS | SUPER_HARDWARE | SUPER_SHUTDOWN_LINE;
    reset();
    int a = add(hw, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    drop();
    CHECK(super_command(&s, now, a, SUPER_CMD_KILL) == SUPER_REFUSED);
    CHECK(super_command(&s, now, a, SUPER_CMD_RESTART) == SUPER_REFUSED);
    CHECK(super_command(&s, now, a, SUPER_CMD_END) == SUPER_REFUSED);
    EXPECT("log kill-refused a; log kill-refused a; log kill-refused a; ");
    // A fault: no verdict, quiesce, reset.
    super_faulted(&s, now, a, inst(a));
    EXPECT("write a; ");
    super_faulted(&s, now, a, inst(a));
    EXPECT("");
    super_shutdown_answered(&s, now, a, inst(a));
    EXPECT("reset a; ");
    // The same if it never takes the line.
    reset();
    a = add(hw, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    super_faulted(&s, now, a, inst(a));
    drop();
    CHECK(super_next_deadline(&s) == now + SUPER_QUIESCE_CAP);
    advance(SUPER_QUIESCE_CAP);
    EXPECT("reset a; ");
    // One that has run resets however it ends.
    reset();
    a = add(hw, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    drop();
    ends(a, 0, SUPER_EXIT);
    EXPECT("release a; hold a; log ended a; reset a; ");
}

// One that does not start is tried again under the limit and then left failed,
// whatever its policy, and nothing is reset: what does not use it goes on.
static void test_hardware_start_fails(void)
{
    reset();
    int a = add(SUPER_EXPORTS | SUPER_HARDWARE, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(0, SUPER_RESTART_NEVER, nullptr, 0);
    int c = add(0, SUPER_RESTART_NEVER, on_a, 1);
    super_boot(&s, now);
    started(b);
    drop();
    CHECK(s.unit[c].state == SUPER_ABSENT);
    for (int i = 0; i <= SUPER_RESTARTS; i++) {
        super_started(&s, now, a, inst(a), SUPER_START_FAILED);
        const char *got = actions();
        CHECK(!strstr(got, "reset"));
        advance(SUPER_BACKOFF_FIRST << i);
        drop();
    }
    CHECK(s.unit[a].state == SUPER_FAILED);
    CHECK(s.unit[b].state == SUPER_RUNNING && s.unit[c].state == SUPER_STARTING);

    // Ending, faulting and never answering before it is ready are the same.
    reset();
    a = add(SUPER_EXPORTS | SUPER_HARDWARE | SUPER_SHUTDOWN_LINE, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    started(a);
    drop();
    ends(a, 1, SUPER_EXIT);
    EXPECT("release a; hold a; log ended a; ");
    advance(SUPER_BACKOFF_FIRST);
    EXPECT("start a; ");
    started(a);
    drop();
    super_faulted(&s, now, a, inst(a));
    EXPECT("kill a; ");
    ends(a, SUPER_FAULT_CODE, SUPER_FAULT);
    drop();
    advance(SUPER_BACKOFF_FIRST * 2);
    EXPECT("start a; ");
    started(a);
    drop();
    advance(SUPER_SILENT_KILL);
    EXPECT("log silent-kill a; kill a; ");
}

static void test_shutdown(void)
{
    reset();
    int a =
        add(SUPER_EXPORTS | SUPER_HARDWARE | SUPER_SHUTDOWN_LINE, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(SUPER_EXPORTS | SUPER_REMOTE, SUPER_RESTART_ALWAYS, nullptr, 0);
    int c = add(SUPER_EXPORTS | SUPER_SHUTDOWN_LINE, SUPER_RESTART_ALWAYS, nullptr, 0);
    int d = add(0, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    up(b);
    up(c);
    started(d);
    drop();
    super_shutdown(&s, now);
    EXPECT("write c; "); // the last started first
    CHECK(super_command(&s, now, d, SUPER_CMD_KILL) == SUPER_REFUSED);
    CHECK(super_next_deadline(&s) <= now + SUPER_SHUTDOWN_CAP);
    advance(SUPER_SHUTDOWN_CAP - 1);
    CHECK(!strstr(actions(), "write"));
    advance(1); // the cap
    CHECK(strstr(actions(), "log late c; write a; "));
    super_shutdown_answered(&s, now, c, inst(c)); // late
    EXPECT("");
    super_shutdown_answered(&s, now, a, inst(a));
    EXPECT("kill d; kill c; "); // neither the hardware service nor the remote set
    ends(d, 0, SUPER_KILLED);
    EXPECT("release d; log ended d; ");
    ends(c, 0, SUPER_KILLED);
    EXPECT("release c; hold c; log ended c; kill b; ");
    ends(b, 0, SUPER_KILLED);
    EXPECT("release b; hold b; log ended b; down; ");
    advance(SUPER_RESTART_WINDOW);
    EXPECT(""); // nothing comes back
    super_shutdown_refused(&s, now);
    EXPECT("start b; start c; start d; ");

    // A service that ends during its line ends the wait.
    reset();
    a = add(SUPER_EXPORTS | SUPER_SHUTDOWN_LINE, SUPER_RESTART_ALWAYS, nullptr, 0);
    super_boot(&s, now);
    up(a);
    drop();
    super_shutdown(&s, now);
    EXPECT("write a; ");
    ends(a, 0, SUPER_EXIT);
    EXPECT("release a; hold a; log ended a; down; ");
}

static void test_until(void)
{
    reset();
    int a = add(SUPER_UNTIL, SUPER_RESTART_NEVER, nullptr, 0);
    int b = add(SUPER_UNTIL, SUPER_RESTART_NEVER, nullptr, 0);
    int c = add(SUPER_UNTIL, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    started(a);
    started(b);
    started(c);
    drop();
    ends(b, 0, SUPER_EXIT);
    ends(c, 3, SUPER_EXIT);
    CHECK(!strstr(actions(), "launch-done"));
    ends(a, 5, SUPER_EXIT);
    CHECK(strstr(actions(), "launch-done 3; "));
}

static void test_heartbeat(void)
{
    reset();
    int a = add(SUPER_EXPORTS | SUPER_REMOTE, SUPER_RESTART_ALWAYS, nullptr, 0);
    int b = add(SUPER_EXPORTS, SUPER_RESTART_NEVER, nullptr, 0);
    super_boot(&s, now);
    drop();
    CHECK(!super_healthy(&s, now));
    advance(SUPER_PING_PERIOD);
    EXPECT(""); // not ready: nothing
    up(a);
    up(b);
    drop();
    CHECK(super_healthy(&s, now));
    advance(SUPER_PING_PERIOD);
    EXPECT("beat; ping a; ");
    answered(a);
    advance(SUPER_PING_PERIOD);
    EXPECT("beat; ping a; ");
    // It hangs: after the deadline the beat stops, the pings go on.
    advance(SUPER_PING_DEADLINE);
    EXPECT("ping a; ");
    CHECK(!super_healthy(&s, now));
    answered(a);
    CHECK(super_healthy(&s, now));
    ends(a, 1, SUPER_EXIT);
    CHECK(!super_healthy(&s, now));
}

static void test_bounds(void)
{
    reset();
    for (unsigned i = 0; i < SUPER_UNITS_MAX; i++)
        CHECK(add(SUPER_EXPORTS, SUPER_RESTART_ALWAYS, nullptr, 0) == (int)i);
    CHECK(add(0, SUPER_RESTART_NEVER, nullptr, 0) == -1);
    super_boot(&s, now);
    struct super_action act;
    unsigned n = 0;
    while (super_next(&s, &act))
        n++;
    CHECK(n == SUPER_UNITS_MAX);
}

int main(void)
{
    test_order_and_ready();
    test_death_ends_the_wait();
    test_instances();
    test_silent();
    test_policy();
    test_backoff_and_limit();
    test_commands();
    test_apps();
    test_retry_when_a_dependency_is_ready();
    test_start_failures();
    test_faults();
    test_hardware();
    test_hardware_start_fails();
    test_shutdown();
    test_until();
    test_heartbeat();
    test_bounds();
    return TEST_RESULT();
}
