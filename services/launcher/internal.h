// SPDX-License-Identifier: BSD-2-Clause
// Between the files of the launcher (system §7.3). Everything here belongs to
// the dispatcher's thread but the job, which is the worker's while it is busy.
#pragma once
#include <crashlog/crashlog.h>
#include <grants/grants.h>
#include <launch/launch.h>
#include <manifest/manifest.h>
#include <nodeserve/nodeserve.h>
#include <rt/format.h>
#include <rt/string.h>
#include <super/super.h>
#include <urt/runtime.h>

#define PAGE VX_PAGE_SIZE

enum {
    // Each may hold a source of the dispatcher's (DISPATCH_SOURCES): its probe,
    // or its endpoint while it is down.
    UNITS_MAX = 48,
    GRANT_RECORDS = 1024,
    REVOKES_MAX = 256,
    PIDS_MAX = 128,
    ENV_BYTES = 4096,
    CHILDREN_MAX = 64,     // registered by the programs that launched them
    POSTS_MAX = 32,        // on /srv by programs
    SERVICE_BUDGET = 8192, // pages a service may use
    // The hardware service's: each driver's budget comes out of it, and a board
    // has two disks and two network cards.
    HARDWARE_BUDGET = 12288,
    SERVICE_PRIORITY = 5,
    SERVICE_MAX_PRIORITY = 8,
    // A grant line: its words quoted, which at most doubles them and adds two.
    COMMAND_MAX = GRANT_PATH_MAX + 64 + 3 * GRANT_WORDS_MAX,
};

static_assert(MANIFEST_GRANT_BYTES_MAX == GRANT_WORDS_MAX);
static_assert(NODESERVE_WORDS >= GRANT_WORDS_MAX);

// Grant records whose server is the launcher's own trees.
#define SERVER_LAUNCHER UINT32_MAX

#define NODE_ALL_RIGHTS                                                                            \
    (NODE_RIGHTS_READ | NODE_RIGHTS_WRITE | NODE_RIGHTS_CREATE | NODE_RIGHTS_REMOVE |              \
     NODE_RIGHTS_EXEC | NODE_RIGHTS_ATTACH)

struct unit {
    const struct manifest *m;
    struct super_dep dep[MANIFEST_WIRES_MAX + 1];
    unsigned deps;
    struct handle endpoint; // the durable one (§5.1); none if it does not export
    struct handle admin;    // the worker's copy of it, with CALL; its to use
    bool bootfs;            // `resource bootfs`: loaded from the boot image

    // the current instance
    uint32_t instance; // 0: none
    bool start_due;    // waiting for the worker before it can be launched
    struct handle domain, status;
    struct reply_token fault_token; // of the fault it is frozen in
    bool faulted;
    uint64_t pid;
    struct handle notes;
    bool shutdown_due;

    // the call that asks whether it answers
    struct handle probe;
    uint32_t probe_instance;
    int probe_source;

    int held_source; // its endpoint, while the launcher answers for it; -1
    struct treenode *proc_dir, *srv_node;
};

// A process of /proc is named by one number: a unit's, or a child's.
#define REF_CHILD 0x10000
// Fault cookies: a unit's is instance << 16 | unit, a child's this.
#define COOKIE_CHILD (UINT64_C(1) << 63)

// A program that a service, or a program of its, launched and registered
// (system §7.3): its faults come here, it is listed, and it takes notes and
// `kill`. unit is the process group's leader.
struct child {
    bool used, faulted;
    int unit; // -1: none
    uint32_t serial;
    uint64_t pid;
    struct handle domain, status, notes;
    char name[VX_OBJECT_NAME];
    struct treenode *dir;
};

// A capability a program posted on /srv (system §5.2).
struct post {
    struct handle object; // none: a free entry
    struct treenode *node;
};

// What the worker does in one go: it waits for services, the loop never does.
enum job_kind { JOB_NONE, JOB_START, JOB_REVOKE, JOB_SHUTDOWN, JOB_SRV, JOB_PUSH };

struct job_write {
    int server;
    char text[COMMAND_MAX];
};

struct job {
    enum job_kind kind;
    int unit;
    uint32_t instance;
    unsigned writes;
    struct job_write write[MANIFEST_WIRES_MAX];
    char fetch[VX_IMAGE_PATH_MAX]; // a program to get from bootfs; "" for none
    const char *file, *text;       // a shutdown line
    uint64_t ticket;               // of a /srv connection
    struct handle badge;
    int32_t result;
};

struct revoke {
    uint32_t server;
    uint64_t cookie;
};

struct launcher {
    struct super super;
    struct unit unit[UNITS_MAX];
    unsigned units;
    struct dispatcher loop;
    struct dispatch_timer deadline, soon;
    struct handle boot_image, log;
    struct handle reset; // a Trap, once the lease on all hardware has been granted
    const uint8_t *image;
    size_t image_size;
    struct handle kernel; // faults and ends arrive here

    struct child child[CHILDREN_MAX];
    uint32_t next_child;
    struct post post[POSTS_MAX];

    struct grant grant_record[GRANT_RECORDS];
    struct grant_table grants;
    struct revoke revoke[REVOKES_MAX];
    unsigned revokes;

    struct vx_images images; // the worker's while it is busy
    struct job job;
    bool busy;
    struct handle job_signal;
    _Atomic bool job_done;
    struct vx_thread worker;

    // the launcher's own trees
    struct handle endpoint;
    struct nodetree *tree;
    struct nodeserve serve;
    struct treenode *proc, *crash_dir;
    struct crash_store crash;
    struct treenode *crash_node[CRASH_RECORDS];
    uint64_t crash_number[CRASH_RECORDS];
    uint64_t next_pid;
    unsigned cpu_open;
    struct dispatch_timer cpu_timer;
    struct nodetree_source cpu_source;
    uint32_t cpu_busy;
    uint64_t cpu_at, cpu_ns;

    uint64_t exit_code; // of the launch, once every `until` service has ended
};

extern struct launcher L;

uint64_t launcher_now(void);
// Takes what lib/super asks for and does it, then sees to what follows.
void launcher_pump(void);
// Pumps from the loop, soon: for a tree's callbacks, which must not.
void launcher_kick(void);

// ---- start.c ----

void unit_start(int u);
void unit_job(int u, struct job *job);
// The program's path in the boot image, which names its executable Memory too.
void unit_path(int u, char name[VX_IMAGE_PATH_MAX]);
void unit_launch(int u); // once the worker has done its part
void unit_release(int u);
void unit_kill(int u, uint64_t code);
void unit_probe(int u);
void unit_probe_cancel(int u);
void units_hold(void); // answers for those that are down and staying down
// The record and badge of one capability. 0, or a status negated.
int32_t badge_for(uint32_t server, uint64_t client, const char *path, uint32_t rights,
                  const char *const *words, unsigned word_count, struct handle *badge,
                  struct job_write *write);

// ---- worker.c ----

void worker_start(void);
// Gives it its next job, if it has none, and launches what needs none. True if
// lib/super then has more to say.
bool worker_feed(void);
void worker_connect(uint64_t ticket, struct handle badge, const struct job_write *write);
void worker_done(void *ctx);

// ---- fault.c ----

void kernel_ready(void *ctx, uint64_t bits);
void fault_answer(struct unit *unit, uint64_t code); // ends the domain

// ---- tree.c ----

void tree_setup(void);
void tree_process_add(int u);
void tree_process_remove(int u);
void tree_crash_add(uint64_t number);
void tree_srv_add(int u);
void tree_child_add(struct child *c);

// ---- children.c ----

// A registration: the handles are the launcher's from here.
enum node_error child_add(int unit, const char *name, struct handle domain, struct handle status,
                          struct handle notes);
void child_ended(struct child *c);
// The child a fault or end cookie names, or null if it is gone.
struct child *child_of(uint64_t cookie);
enum node_error ref_kill(int ref);
// A note to one process, or with group to all of its process group.
enum node_error ref_note(int ref, const char *text, size_t n, bool group);
