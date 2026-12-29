// SPDX-License-Identifier: BSD-2-Clause
#include <super/super.h>

const char *super_state_name(enum super_state state)
{
    static const char *const names[] = {"absent", "starting", "running", "exited",
                                        "failed", "stopped",  "rebuild"};
    return names[state];
}

static void emit(struct super *s, enum super_action_kind kind, int unit, enum super_log log,
                 uint64_t code)
{
    if (s->tail - s->head == SUPER_ACTIONS_MAX)
        __builtin_trap(); // the actions were not taken
    s->action[s->tail++ % SUPER_ACTIONS_MAX] = (struct super_action){
        .kind = kind,
        .log = log,
        .unit = unit,
        .instance = unit < 0 ? 0 : s->unit[unit].instance,
        .code = code,
    };
}

static void note(struct super *s, int unit, enum super_log log, uint64_t code)
{
    emit(s, SUPER_ACT_LOG, unit, log, code);
}

bool super_next(struct super *s, struct super_action *action)
{
    if (s->head == s->tail)
        return false;
    *action = s->action[s->head++ % SUPER_ACTIONS_MAX];
    return true;
}

static bool alive(const struct super_unit *u)
{
    return u->state == SUPER_STARTING || u->state == SUPER_RUNNING;
}

static bool has(const struct super_unit *u, enum super_flags flag)
{
    return u->config.flags & flag;
}

// The unit of an event, if the news is about its current instance.
static struct super_unit *current(struct super *s, int unit, uint32_t instance)
{
    if (unit < 0 || (unsigned)unit >= s->count)
        return nullptr;
    struct super_unit *u = &s->unit[unit];
    return alive(u) && u->instance == instance ? u : nullptr;
}

// Nothing it uses is still expected to answer: each is ready, or has ended.
static bool deps_settled(const struct super *s, const struct super_unit *u)
{
    for (unsigned i = 0; i < u->config.dep_count; i++) {
        enum super_state state = s->unit[u->config.deps[i].unit].state;
        if (state == SUPER_ABSENT || state == SUPER_STARTING)
            return false;
    }
    return true;
}

// Every dependency it cannot do without is ready.
static bool deps_ready(const struct super *s, const struct super_unit *u)
{
    for (unsigned i = 0; i < u->config.dep_count; i++) {
        if (!u->config.deps[i].optional && s->unit[u->config.deps[i].unit].state != SUPER_RUNNING)
            return false;
    }
    return true;
}

static bool holds_users(const struct super *s, unsigned unit)
{
    for (unsigned i = 0; i < s->count; i++) {
        const struct super_unit *u = &s->unit[i];
        if (u->state != SUPER_ABSENT && !(u->state == SUPER_EXITED && u->pending))
            continue;
        for (unsigned k = 0; k < u->config.dep_count; k++) {
            if (u->config.deps[k].unit == unit)
                return true;
        }
    }
    return false;
}

static void start(struct super *s, uint64_t now, int unit)
{
    struct super_unit *u = &s->unit[unit];
    u->instance++;
    u->state = SUPER_STARTING;
    u->pending = u->killing = u->quiescing = false;
    u->silent_at = now + SUPER_SILENT_KILL;
    u->log_at = u->silent_logged ? SUPER_NEVER : now + SUPER_SILENT_LOG;
    emit(s, SUPER_ACT_START, unit, SUPER_LOG_NONE, 0);
}

static bool due(const struct super_unit *u, uint64_t now)
{
    return u->state == SUPER_ABSENT ||
           (u->state == SUPER_EXITED && u->pending && now >= u->restart_at);
}

static void schedule(struct super *s, uint64_t now)
{
    if (!s->booted || s->phase != SUPER_PHASE_RUN)
        return;
    for (unsigned i = 0; i < s->count; i++) {
        if (due(&s->unit[i], now) && deps_settled(s, &s->unit[i]))
            start(s, now, (int)i);
    }
}

// Forgets restarts that have left the window.
static void prune(struct super_unit *u, uint64_t now)
{
    unsigned kept = 0;
    for (unsigned i = 0; i < u->history_count; i++) {
        if (u->history[i] + SUPER_RESTART_WINDOW > now)
            u->history[kept++] = u->history[i];
    }
    u->history_count = kept;
}

// A restart by policy: counted, delayed, and refused past the limit.
static void restart_by_policy(struct super *s, uint64_t now, int unit)
{
    struct super_unit *u = &s->unit[unit];
    prune(u, now);
    if (u->history_count == SUPER_RESTARTS) {
        u->state = SUPER_FAILED;
        note(s, unit, SUPER_LOG_FAILED, u->code);
        return;
    }
    u->restart_at = now + (SUPER_BACKOFF_FIRST << u->history_count);
    u->history[u->history_count++] = now;
    u->restarts++;
    u->pending = true;
    u->state = SUPER_EXITED;
}

static void until_ended(struct super *s, const struct super_unit *u)
{
    if (!has(u, SUPER_UNTIL) || !s->until_left)
        return;
    if (!s->until_code && (u->cause != SUPER_EXIT || u->code))
        s->until_code = u->code ? u->code : 1;
    if (!--s->until_left)
        emit(s, SUPER_ACT_LAUNCH_DONE, -1, SUPER_LOG_NONE, s->until_code);
}

static void shutdown_step(struct super *s, uint64_t now);

// The current instance is over: it ended, or never started.
static void over(struct super *s, uint64_t now, int unit, uint64_t code, enum super_cause cause,
                 bool rebuild)
{
    struct super_unit *u = &s->unit[unit];
    bool ran = u->state == SUPER_RUNNING;
    u->code = code;
    u->cause = cause;
    u->state = SUPER_EXITED;
    u->pending = u->killing = u->quiescing = false;
    emit(s, SUPER_ACT_RELEASE, unit, SUPER_LOG_NONE, 0);
    if (has(u, SUPER_EXPORTS))
        emit(s, SUPER_ACT_HOLD, unit, SUPER_LOG_NONE, 0);
    note(s, unit, SUPER_LOG_ENDED, code);
    bool restart_now = u->restart_now;
    u->restart_now = false;

    // Its end leaves its devices running over freed memory. One that never ran
    // has driven none: it is retried, and nothing is reset.
    if (has(u, SUPER_HARDWARE) && ran) {
        emit(s, SUPER_ACT_RESET, unit, SUPER_LOG_NONE, code);
        return;
    }
    if (s->phase != SUPER_PHASE_RUN) {
        u->was_stopped |= u->config.restart != SUPER_RESTART_NEVER;
        until_ended(s, u);
        if (s->line_unit == unit)
            s->line_unit = -1;
        shutdown_step(s, now);
        return;
    }
    until_ended(s, u);
    if (rebuild) {
        u->state = SUPER_REBUILD;
    } else if (restart_now) {
        u->pending = true;
        u->restart_at = now;
    } else {
        bool failed = cause != SUPER_EXIT || code;
        // The hardware service that did not start is tried again whatever its
        // policy says.
        bool wanted =
            !u->ended && (has(u, SUPER_HARDWARE) || u->config.restart == SUPER_RESTART_ALWAYS ||
                          (u->config.restart == SUPER_RESTART_ON_FAILURE && failed));
        if (wanted) {
            u->blamed = !deps_ready(s, u);
            restart_by_policy(s, now, unit);
        } else if (has(u, SUPER_APP)) {
            u->state = SUPER_STOPPED;
        }
    }
}

// A service is ready: what failed for want of it gets another try.
static void ready(struct super *s, uint64_t now, int unit)
{
    struct super_unit *u = &s->unit[unit];
    u->state = SUPER_RUNNING;
    u->silent_logged = false;
    u->answered_at = now;
    for (unsigned i = 0; i < s->count; i++) {
        struct super_unit *w = &s->unit[i];
        if (!w->blamed || !deps_ready(s, w))
            continue;
        w->blamed = false;
        if (w->state == SUPER_FAILED) {
            w->history_count = 0;
            w->state = SUPER_EXITED;
            w->restarts++;
            w->pending = true;
        }
        if (w->state == SUPER_EXITED && w->pending) {
            w->restart_at = now;
            note(s, (int)i, SUPER_LOG_RETRY, 0);
        }
    }
}

bool super_restart_due(const struct super *s, int unit)
{
    return s->unit[unit].state == SUPER_EXITED && s->unit[unit].pending;
}

void super_init(struct super *s)
{
    *s = (struct super){.line_unit = -1};
}

int super_add(struct super *s, const struct super_unit_config *config)
{
    if (s->count == SUPER_UNITS_MAX)
        return -1;
    struct super_unit *u = &s->unit[s->count];
    *u = (struct super_unit){
        .config = *config,
        .state = config->flags & SUPER_APP ? SUPER_STOPPED : SUPER_ABSENT,
    };
    return (int)s->count++;
}

void super_boot(struct super *s, uint64_t now)
{
    s->booted = true;
    s->ping_at = now + SUPER_PING_PERIOD;
    s->until_left = 0;
    for (unsigned i = 0; i < s->count; i++) {
        if (has(&s->unit[i], SUPER_UNTIL))
            s->until_left++;
    }
    schedule(s, now);
}

static bool any_remote(const struct super *s)
{
    for (unsigned i = 0; i < s->count; i++) {
        if (has(&s->unit[i], SUPER_REMOTE))
            return true;
    }
    return false;
}

bool super_healthy(const struct super *s, uint64_t now)
{
    for (unsigned i = 0; i < s->count; i++) {
        const struct super_unit *u = &s->unit[i];
        if (!has(u, SUPER_REMOTE))
            continue;
        if (u->state != SUPER_RUNNING)
            return false;
        if (has(u, SUPER_EXPORTS) && now > u->answered_at + SUPER_PING_DEADLINE)
            return false;
    }
    return true;
}

static void heartbeat(struct super *s, uint64_t now)
{
    if (!s->booted || now < s->ping_at || !any_remote(s))
        return;
    s->ping_at = now + SUPER_PING_PERIOD;
    if (super_healthy(s, now))
        emit(s, SUPER_ACT_HEARTBEAT, -1, SUPER_LOG_NONE, 0);
    for (unsigned i = 0; i < s->count; i++) {
        struct super_unit *u = &s->unit[i];
        if (has(u, SUPER_REMOTE) && has(u, SUPER_EXPORTS) && u->state == SUPER_RUNNING)
            emit(s, SUPER_ACT_PING, (int)i, SUPER_LOG_NONE, 0);
    }
}

// ---- shutdown ----

// Kills every live unit that is, or is not, of the remote set, the last first.
// False if there were none left to wait for.
static bool stop_group(struct super *s, bool remote, bool kill)
{
    bool any = false;
    for (unsigned i = s->count; i-- > 0;) {
        struct super_unit *u = &s->unit[i];
        if (!alive(u) || has(u, SUPER_HARDWARE) || has(u, SUPER_REMOTE) != remote)
            continue;
        any = true;
        u->was_stopped = true;
        if (kill && !u->killing) {
            u->killing = true;
            emit(s, SUPER_ACT_KILL, (int)i, SUPER_LOG_NONE, 0);
        }
    }
    return any;
}

static void shutdown_step(struct super *s, uint64_t now)
{
    if (s->phase == SUPER_PHASE_LINES) {
        if (s->line_unit >= 0)
            return;
        while (s->line_cursor > 0) {
            unsigned i = --s->line_cursor;
            struct super_unit *u = &s->unit[i];
            if (u->state == SUPER_RUNNING && has(u, SUPER_SHUTDOWN_LINE)) {
                s->line_unit = (int)i;
                s->line_at = now + SUPER_SHUTDOWN_CAP;
                emit(s, SUPER_ACT_SHUTDOWN_WRITE, (int)i, SUPER_LOG_NONE, 0);
                return;
            }
        }
        s->phase = SUPER_PHASE_OTHERS;
        stop_group(s, false, true);
    }
    if (s->phase == SUPER_PHASE_OTHERS && !stop_group(s, false, false)) {
        s->phase = SUPER_PHASE_REMOTE;
        stop_group(s, true, true);
    }
    if (s->phase == SUPER_PHASE_REMOTE && !stop_group(s, true, false)) {
        s->phase = SUPER_PHASE_DOWN;
        emit(s, SUPER_ACT_SHUTDOWN_DONE, -1, SUPER_LOG_NONE, 0);
    }
}

void super_shutdown(struct super *s, uint64_t now)
{
    if (s->phase != SUPER_PHASE_RUN)
        return;
    s->phase = SUPER_PHASE_LINES;
    s->line_cursor = s->count;
    s->line_unit = -1;
    for (unsigned i = 0; i < s->count; i++) {
        struct super_unit *u = &s->unit[i];
        u->was_stopped = u->state == SUPER_ABSENT || (u->state == SUPER_EXITED && u->pending);
        u->pending = u->restart_now = u->blamed = false;
    }
    shutdown_step(s, now);
}

void super_shutdown_answered(struct super *s, uint64_t now, int unit, uint32_t instance)
{
    if (!current(s, unit, instance))
        return;
    struct super_unit *u = &s->unit[unit];
    if (u->quiescing) {
        u->quiescing = false;
        emit(s, SUPER_ACT_RESET, unit, SUPER_LOG_NONE, SUPER_FAULT_CODE);
        return;
    }
    if (s->phase == SUPER_PHASE_LINES && s->line_unit == unit) {
        s->line_unit = -1;
        shutdown_step(s, now);
    }
}

void super_shutdown_refused(struct super *s, uint64_t now)
{
    if (s->phase != SUPER_PHASE_DOWN)
        return;
    s->phase = SUPER_PHASE_RUN;
    for (unsigned i = 0; i < s->count; i++) {
        struct super_unit *u = &s->unit[i];
        if (u->was_stopped && !u->ended) {
            u->state = SUPER_ABSENT;
            u->history_count = 0;
        }
        u->was_stopped = false;
    }
    schedule(s, now);
}

// ---- events ----

// The hardware service cannot go on: ask it to quiesce, then reset.
static void quiesce(struct super *s, uint64_t now, int unit)
{
    struct super_unit *u = &s->unit[unit];
    if (u->quiescing || u->killing)
        return;
    u->killing = true; // one verdict for an instance
    if (has(u, SUPER_SHUTDOWN_LINE)) {
        u->quiescing = true;
        u->quiesce_at = now + SUPER_QUIESCE_CAP;
        emit(s, SUPER_ACT_SHUTDOWN_WRITE, unit, SUPER_LOG_NONE, 0);
    } else {
        emit(s, SUPER_ACT_RESET, unit, SUPER_LOG_NONE, SUPER_FAULT_CODE);
    }
}

void super_tick(struct super *s, uint64_t now)
{
    for (unsigned i = 0; i < s->count; i++) {
        struct super_unit *u = &s->unit[i];
        if (u->quiescing && now >= u->quiesce_at) {
            u->quiescing = false;
            emit(s, SUPER_ACT_RESET, (int)i, SUPER_LOG_NONE, SUPER_FAULT_CODE);
        }
        if (u->state != SUPER_STARTING || !has(u, SUPER_EXPORTS) || u->killing ||
            s->phase != SUPER_PHASE_RUN)
            continue;
        if (now >= u->silent_at) {
            note(s, (int)i, SUPER_LOG_SILENT_KILL, 0);
            // Not ready: it has driven no device, the hardware service included.
            u->killing = true;
            emit(s, SUPER_ACT_KILL, (int)i, SUPER_LOG_NONE, 0);
        } else if (now >= u->log_at && holds_users(s, i)) {
            u->silent_logged = true;
            u->log_at = SUPER_NEVER;
            note(s, (int)i, SUPER_LOG_SILENT, 0);
        }
    }
    if (s->phase == SUPER_PHASE_LINES && s->line_unit >= 0 && now >= s->line_at) {
        note(s, s->line_unit, SUPER_LOG_SHUTDOWN_LATE, 0);
        s->line_unit = -1;
        shutdown_step(s, now);
    }
    heartbeat(s, now);
    schedule(s, now);
}

static void earlier(uint64_t *at, uint64_t t)
{
    if (t < *at)
        *at = t;
}

uint64_t super_next_deadline(const struct super *s)
{
    uint64_t at = SUPER_NEVER;
    bool run = s->phase == SUPER_PHASE_RUN;
    for (unsigned i = 0; i < s->count; i++) {
        const struct super_unit *u = &s->unit[i];
        if (u->quiescing)
            earlier(&at, u->quiesce_at);
        if (!run)
            continue;
        // One that waits for a dependency is started by that one's event.
        if (u->state == SUPER_EXITED && u->pending && deps_settled(s, u))
            earlier(&at, u->restart_at);
        if (u->state == SUPER_STARTING && has(u, SUPER_EXPORTS) && !u->killing) {
            earlier(&at, u->silent_at);
            if (u->log_at != SUPER_NEVER && holds_users(s, i))
                earlier(&at, u->log_at);
        }
    }
    if (s->phase == SUPER_PHASE_LINES && s->line_unit >= 0)
        earlier(&at, s->line_at);
    if (s->booted && any_remote(s))
        earlier(&at, s->ping_at);
    return at;
}

void super_started(struct super *s, uint64_t now, int unit, uint32_t instance,
                   enum super_start_result result)
{
    struct super_unit *u = current(s, unit, instance);
    if (!u)
        return;
    if (result != SUPER_START_OK) {
        over(s, now, unit, 1, SUPER_FAULT, result == SUPER_START_OTHER_SYSTEM);
    } else if (u->state == SUPER_STARTING) {
        if (has(u, SUPER_EXPORTS)) {
            u->silent_at = now + SUPER_SILENT_KILL;
            emit(s, SUPER_ACT_PROBE, unit, SUPER_LOG_NONE, 0);
        } else {
            ready(s, now, unit);
        }
    }
    schedule(s, now);
}

void super_answered(struct super *s, uint64_t now, int unit, uint32_t instance)
{
    struct super_unit *u = current(s, unit, instance);
    if (!u || u->killing)
        return;
    if (u->state == SUPER_STARTING)
        ready(s, now, unit);
    else
        u->answered_at = now;
    schedule(s, now);
}

void super_ended(struct super *s, uint64_t now, int unit, uint32_t instance, uint64_t code,
                 enum super_cause cause)
{
    if (!current(s, unit, instance))
        return;
    over(s, now, unit, code, cause, false);
    schedule(s, now);
}

void super_faulted(struct super *s, uint64_t now, int unit, uint32_t instance)
{
    struct super_unit *u = current(s, unit, instance);
    if (!u)
        return;
    if (has(u, SUPER_HARDWARE) && u->state == SUPER_RUNNING) {
        quiesce(s, now, unit);
    } else {
        u->killing = true;
        emit(s, SUPER_ACT_KILL, unit, SUPER_LOG_NONE, SUPER_FAULT_CODE);
    }
}

static void kill(struct super *s, int unit)
{
    struct super_unit *u = &s->unit[unit];
    if (u->killing)
        return;
    u->killing = true;
    emit(s, SUPER_ACT_KILL, unit, SUPER_LOG_NONE, 0);
}

enum super_result super_command(struct super *s, uint64_t now, int unit, enum super_command command)
{
    if (unit < 0 || (unsigned)unit >= s->count)
        return SUPER_NO_UNIT;
    struct super_unit *u = &s->unit[unit];
    if (s->phase != SUPER_PHASE_RUN)
        return SUPER_REFUSED;
    if (has(u, SUPER_HARDWARE)) {
        note(s, unit, SUPER_LOG_KILL_REFUSED, 0);
        return SUPER_REFUSED;
    }
    switch (command) {
    case SUPER_CMD_KILL:
        if (!alive(u))
            return SUPER_NOT_RUNNING;
        kill(s, unit);
        break;
    case SUPER_CMD_RESTART:
        u->ended = false;
        u->history_count = 0;
        if (alive(u)) {
            u->restart_now = true;
            kill(s, unit);
        } else if (u->state == SUPER_ABSENT || u->state == SUPER_STOPPED) {
            return SUPER_NOT_RUNNING; // about to start anyway, or an app: start it
        } else {
            u->state = SUPER_EXITED;
            u->pending = true;
            u->restart_at = now;
        }
        break;
    case SUPER_CMD_START:
        if (!has(u, SUPER_APP))
            return SUPER_REFUSED;
        if (alive(u) || u->state == SUPER_ABSENT)
            return SUPER_BUSY;
        u->ended = false;
        u->pending = false;
        u->history_count = 0;
        u->state = SUPER_ABSENT;
        break;
    case SUPER_CMD_END:
        u->ended = true;
        u->restart_now = u->pending = u->blamed = false;
        if (alive(u))
            kill(s, unit);
        else if (u->state == SUPER_ABSENT)
            u->state = has(u, SUPER_APP) ? SUPER_STOPPED : SUPER_EXITED;
        else if (has(u, SUPER_APP))
            u->state = SUPER_STOPPED;
        break;
    }
    schedule(s, now);
    return SUPER_OK;
}
