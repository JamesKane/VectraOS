// SPDX-License-Identifier: BSD-2-Clause
// Service manifests (system §7.3): one directive a line, lexed by textrec. A
// parsed manifest points into the scratch buffer it was given; the checks of a
// whole set give the order to start it in. Policy only: no system calls.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define MANIFEST_ARGS_MAX 32
#define MANIFEST_ENV_MAX 32
#define MANIFEST_WIRES_MAX 32 // use and mount lines together
#define MANIFEST_GRANTS_MAX 16
#define MANIFEST_GRANT_WORDS_MAX 64
// The bytes of one service's grant words, each with its NUL: what a grant record
// holds (GRANT_WORDS_MAX).
#define MANIFEST_GRANT_BYTES_MAX 256
#define MANIFEST_SET_MAX 256
#define MANIFEST_NAME_MAX 63
#define MANIFEST_STACK_MIN 4
#define MANIFEST_STACK_MAX 1024

enum manifest_resource {
    MANIFEST_RES_MMIO, // marks the one hardware service
    MANIFEST_RES_IOMMU,
    MANIFEST_RES_MSI,
    MANIFEST_RES_POWER,
    MANIFEST_RES_CLOCK,
    MANIFEST_RES_PROFILE,
    MANIFEST_RES_GPUPRIORITY,
    MANIFEST_RES_CPUCONTROL,
    MANIFEST_RES_PRESSURE,
    MANIFEST_RES_INFO,
    MANIFEST_RES_TRACING,
    MANIFEST_RES_DEBUGLOG,
    MANIFEST_RES_BOOTDATA,
    MANIFEST_RES_BOOTFS,
    MANIFEST_RES_LAUNCHER, // /svc/launcher
    MANIFEST_RES_MACHINE,  // /svc/machine
    MANIFEST_RES_PROGRAMS,
    // One node file each (system §7.3): at most one manifest says each.
    MANIFEST_RES_NODE_KEY,
    MANIFEST_RES_NODE_TRUST,
    MANIFEST_RES_NODE_NET,
    MANIFEST_RES_COUNT,
};
const char *manifest_resource_name(enum manifest_resource r);

enum manifest_restart {
    MANIFEST_RESTART_NEVER, // the default
    MANIFEST_RESTART_ON_FAILURE,
    MANIFEST_RESTART_ALWAYS,
};

enum manifest_wire_flags {
    MANIFEST_OPTIONAL = 1,
    MANIFEST_BEFORE = 2,
    MANIFEST_AFTER = 4,
    MANIFEST_CREATE = 8,
};

// A use or a mount line.
struct manifest_wire {
    const char *service;
    const char *name; // use: the name under /svc; mount: nullptr
    const char *path; // mount: where; use: nullptr
    const char *sub;  // mount: the directory of the service's tree, "" for all
    unsigned flags, line;
};

// A grant line: words[first .. first + count) of the manifest.
struct manifest_grant {
    const char *service;
    uint16_t first, count;
    unsigned line;
};

struct manifest {
    const char *file;
    const char *service, *program;
    const char *args[MANIFEST_ARGS_MAX], *env[MANIFEST_ENV_MAX];
    unsigned arg_count, env_count;
    // nullptr if not said; the words of a line joined by one space.
    const char *describe, *group, *icon, *app;
    const char *shutdown_file, *shutdown_text;
    bool exports, per_client, srv, loads, push, early, until, preferences, test;
    enum manifest_restart restart;
    unsigned stack;     // pages of the first thread
    int priority;       // -1: the launcher's own
    uint32_t resources; // bit per enum manifest_resource
    struct manifest_wire wires[MANIFEST_WIRES_MAX];
    unsigned wire_count;
    struct manifest_grant grants[MANIFEST_GRANTS_MAX];
    unsigned grant_count;
    const char *words[MANIFEST_GRANT_WORDS_MAX];
    unsigned word_count;

    // The lines an error of the set may have to name.
    unsigned service_line, program_line, restart_line, early_line, until_line, shutdown_line,
        priority_line, group_line, push_line, app_line, resource_line[MANIFEST_RES_COUNT];
};

static inline bool manifest_has(const struct manifest *m, enum manifest_resource r)
{
    return m->resources >> r & 1;
}

struct manifest_error {
    const char *file;
    unsigned line;
    char message[160];
};

// Parses one manifest. file and scratch (length + 1 bytes) must live as long as
// m, and so must nothing else: text is not kept. False: error says where.
bool manifest_parse(struct manifest *m, const char *file, const char *text, size_t length,
                    char *scratch, struct manifest_error *error);

// What the set is checked against.
struct manifest_world {
    // Trees the launcher serves itself, such as "env" and "proc": they may be
    // used and mounted, and no manifest may take their names.
    const char *const *builtins;
    unsigned builtin_count;
    // The programs there are; nullptr checks none.
    const char *const *programs;
    unsigned program_count;
    // The remote set (platform §7.1), by service name: started before anything
    // it does not depend on. Names with no manifest are ignored.
    const char *const *remote;
    unsigned remote_count;
};

// Checks the manifests against each other and gives the order to start them in:
// order[0 .. n) are indices into m, each service after all it uses; the early
// ones first, then the remote set, then the rest, apps last. n is at most
// MANIFEST_SET_MAX.
bool manifest_set_check(const struct manifest *const *m, size_t n,
                        const struct manifest_world *world, uint16_t *order,
                        struct manifest_error *error);

// The service a set member's use or mount names, or -1: a builtin, or an
// optional one that is not there.
int manifest_set_find(const struct manifest *const *m, size_t n, const char *service);

// What an app on the volume may ask (system §7.3): the program's own
// directives, and of the services it uses or mounts only env and those its
// install record grants. name is the app's directory.
bool manifest_check_app(const struct manifest *m, const char *name, const char *const *granted,
                        unsigned granted_count, struct manifest_error *error);

// internal, shared by the two translation units
__attribute__((format(printf, 4, 5))) bool
manifest_fail(struct manifest_error *error, const char *file, unsigned line, const char *fmt, ...);
