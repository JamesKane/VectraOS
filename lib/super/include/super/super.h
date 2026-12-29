// SPDX-License-Identifier: BSD-2-Clause
// Supervision (system §7.3), used by the launcher for services and by devmgr for
// drivers. It makes no calls: the caller tells it what happened and the time,
// then takes the actions super_next gives, in order, until it gives none. Every
// call ends with that drain; super_next_deadline says when to call super_tick.
// Times are nanoseconds of one monotonic clock.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define SUPER_UNITS_MAX 256
#define SUPER_ACTIONS_MAX 2048
#define SUPER_NEVER UINT64_MAX

#define SUPER_SECOND 1000000000ull
#define SUPER_SILENT_LOG (2 * SUPER_SECOND)      // silent with users held: logged
#define SUPER_SILENT_KILL (10 * SUPER_SECOND)    // silent: killed
#define SUPER_BACKOFF_FIRST (SUPER_SECOND / 10)  // then doubled
#define SUPER_RESTARTS 5                         // at most, within
#define SUPER_RESTART_WINDOW (30 * SUPER_SECOND) //
#define SUPER_PING_PERIOD (2 * SUPER_SECOND)     // of the remote set
#define SUPER_PING_DEADLINE (5 * SUPER_SECOND)   // an answer older than this is none
#define SUPER_SHUTDOWN_CAP (60 * SUPER_SECOND)   // for each shutdown line
#define SUPER_QUIESCE_CAP (5 * SUPER_SECOND)     // the hardware service's, on a fault
#define SUPER_FAULT_CODE 0x46u

enum super_restart { SUPER_RESTART_NEVER, SUPER_RESTART_ON_FAILURE, SUPER_RESTART_ALWAYS };

enum super_flags {
    SUPER_EXPORTS = 1,       // ready when it answers; else when started
    SUPER_UNTIL = 2,         // the launch ends when all of these have
    SUPER_HARDWARE = 4,      // once ready never killed: quiesced, then the machine reset
    SUPER_REMOTE = 8,        // of the remote set: pinged, stopped last
    SUPER_APP = 16,          // started only by command
    SUPER_SHUTDOWN_LINE = 32 // takes a line before anything is ended
};

struct super_dep {
    uint16_t unit;
    bool optional;
};

struct super_unit_config {
    enum super_restart restart;
    unsigned flags;
    const struct super_dep *deps; // the caller's, as long as the unit
    unsigned dep_count;
};

enum super_state {
    SUPER_ABSENT,   // to be started, waiting for what it uses
    SUPER_STARTING, // started, not yet ready
    SUPER_RUNNING,  // ready
    SUPER_EXITED,   // ended; a restart may be due
    SUPER_FAILED,   // the restart limit
    SUPER_STOPPED,  // an app not started
    SUPER_REBUILD,  // its binary was built for another system
};
// "starting", "running" and so on, for status.
const char *super_state_name(enum super_state state);

enum super_cause { SUPER_EXIT, SUPER_FAULT, SUPER_KILLED };

enum super_start_result {
    SUPER_START_OK,
    SUPER_START_FAILED,
    SUPER_START_OTHER_SYSTEM, // state rebuild
};

enum super_command {
    SUPER_CMD_KILL,    // end it; its policy applies
    SUPER_CMD_RESTART, // end it and start it again; not counted
    SUPER_CMD_START,   // an app
    SUPER_CMD_END,     // end it for good: policy does not restart it
};

enum super_result {
    SUPER_OK,
    SUPER_NO_UNIT,
    SUPER_REFUSED, // the hardware service, a start of no app, or shutting down
    SUPER_BUSY,    // already running
    SUPER_NOT_RUNNING,
};

enum super_action_kind {
    SUPER_ACT_START,          // start instance of unit; answer with super_started
    SUPER_ACT_PROBE,          // make the first call on its export; super_answered
    SUPER_ACT_KILL,           // end the instance's domain (code: what to end it with)
    SUPER_ACT_RELEASE,        // the instance ended: release all it was handed
    SUPER_ACT_HOLD,           // hold its endpoint and answer `stale`
    SUPER_ACT_PING,           // a heartbeat call of a remote member; super_answered
    SUPER_ACT_HEARTBEAT,      // every remote member answers: send the watchdog's
    SUPER_ACT_SHUTDOWN_WRITE, // write its shutdown line; super_shutdown_answered
    SUPER_ACT_RESET,          // reset the machine, the unit being why
    SUPER_ACT_LAUNCH_DONE,    // every `until` unit ended; code: the launch's
    SUPER_ACT_SHUTDOWN_DONE,  // all is stopped: reboot, warm boot or power off
    SUPER_ACT_LOG,
};

enum super_log {
    SUPER_LOG_NONE,
    SUPER_LOG_SILENT,        // has not answered, and holds its users
    SUPER_LOG_SILENT_KILL,   // the deadline passed
    SUPER_LOG_ENDED,         // code: how
    SUPER_LOG_FAILED,        // restarted too often
    SUPER_LOG_RETRY,         // what it lacked is ready: started again
    SUPER_LOG_KILL_REFUSED,  // the hardware service
    SUPER_LOG_SHUTDOWN_LATE, // did not take its line in time
};

struct super_action {
    enum super_action_kind kind;
    enum super_log log;
    int unit; // -1: none
    uint32_t instance;
    uint64_t code;
};

struct super_unit {
    struct super_unit_config config;
    enum super_state state;
    uint32_t instance; // of the current or last one, from 1
    unsigned restarts; // by policy, since boot
    uint64_t code;     // of the last end
    enum super_cause cause;

    // the library's
    bool pending;     // a restart is due at restart_at
    bool restart_now; // a command restart is ending the instance
    bool ended;       // by command: policy does not restart it
    bool blamed;      // ended while something it needs was down
    bool silent_logged, killing, quiescing, was_stopped;
    uint64_t restart_at, silent_at, log_at, answered_at, quiesce_at;
    uint64_t history[SUPER_RESTARTS];
    unsigned history_count;
};

enum super_phase {
    SUPER_PHASE_RUN,
    SUPER_PHASE_LINES,  // writing shutdown lines
    SUPER_PHASE_OTHERS, // ending all but the remote set
    SUPER_PHASE_REMOTE,
    SUPER_PHASE_DOWN,
};

struct super {
    struct super_unit unit[SUPER_UNITS_MAX];
    unsigned count;
    bool booted;
    enum super_phase phase;
    int line_unit; // whose shutdown line is out, or -1
    unsigned line_cursor;
    uint64_t line_at, ping_at;
    unsigned until_left;
    uint64_t until_code;

    struct super_action action[SUPER_ACTIONS_MAX];
    unsigned head, tail;
};

void super_init(struct super *s);
// Adds a unit and gives its index, or -1 if full. Units are started, and the
// shutdown lines written last first, in index order: add them in start order
// (manifest_set_check). After super_boot an app is added stopped, anything else
// is started when it can be.
int super_add(struct super *s, const struct super_unit_config *config);
void super_boot(struct super *s, uint64_t now);

bool super_next(struct super *s, struct super_action *action);
uint64_t super_next_deadline(const struct super *s);
void super_tick(struct super *s, uint64_t now);

// Each names the instance the news is about; news of any other is ignored.
void super_started(struct super *s, uint64_t now, int unit, uint32_t instance,
                   enum super_start_result result);
// The first call on its export was answered, or a ping.
void super_answered(struct super *s, uint64_t now, int unit, uint32_t instance);
void super_ended(struct super *s, uint64_t now, int unit, uint32_t instance, uint64_t code,
                 enum super_cause cause);
// A fault no thread handled; record it first. The thread waits for the verdict:
// KILL with SUPER_FAULT_CODE, or none for a hardware service that has run.
void super_faulted(struct super *s, uint64_t now, int unit, uint32_t instance);
enum super_result super_command(struct super *s, uint64_t now, int unit,
                                enum super_command command);

// Stops everything (system §7.3); SHUTDOWN_DONE says when.
void super_shutdown(struct super *s, uint64_t now);
void super_shutdown_answered(struct super *s, uint64_t now, int unit, uint32_t instance);
// The machine would not reboot: what was stopped is started again.
void super_shutdown_refused(struct super *s, uint64_t now);

// The unit has ended and will be started again.
bool super_restart_due(const struct super *s, int unit);

// Every remote member is running and has answered lately.
bool super_healthy(const struct super *s, uint64_t now);
