// SPDX-License-Identifier: BSD-2-Clause
// Starting a program in a domain of its own (system §7.1), for userboot and for
// tests that need a second program.
#pragma once
#include <sys/sys.h>
#include <urt/startup.h>

struct vx_grant_spec {
    enum vx_startup_type type;
    struct handle handle; // stays the caller's
    uint32_t rights;      // of the copy the program gets
};

struct vx_program {
    const void *elf; // a static PIE
    size_t elf_size;
    const char *name; // the first argument
    uint32_t authorities, max_priority;
    uint64_t budget_pages;
    const struct vx_grant_spec *grants;
    uint32_t grant_count; // at most 16
};

// Makes the domain, loads the image W^X from here, writes the startup block,
// grants the handles (and the domain's own, VX_START_SELF) and starts one
// thread. `self` is the caller's domain. On failure nothing is left running;
// *why, if given, says which step failed.
enum vx_status vx_launch(struct handle self, const struct vx_program *program,
                         struct handle *domain, const char **why);

// Sleeps until the domain is dead (domain_watch, needing INSPECT on it) or the
// deadline passes, and gives its end. VX_TIMED_OUT leaves it running.
enum vx_status vx_wait_dead(struct handle domain, uint64_t deadline, struct vx_domain_status *out);
