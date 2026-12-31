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

// Memory somebody else made, which may be mapped here and read: a Memory of at
// least `pages` whose size is fixed and that no pager serves, so that a touch of
// it neither waits for its maker nor faults by their doing. `flags` are those it
// must also have (VX_MEM_EAGER for a page that is written).
bool vx_memory_steady(struct handle memory, uint64_t pages, uint32_t flags);

// ---- executable files ----

// What a launcher holds of the files it loads: executable Memory, one object for
// each content, handed to every process so that its text is shared (system
// §11.6). bootfs is the producer: a launcher fills the list with what
// `memory(exec)` answers (vx_images_put, vx_images_from_ns). vx_images_add makes
// the Memory itself, for whoever has bytes and MINT_EXEC (userboot, to start
// bootfs; the tests).
#define VX_IMAGES_MAX 40
#define VX_IMAGE_PATH_MAX 64
#define VX_IMAGE_LOADER "lib/ld"

struct vx_image {
    char path[VX_IMAGE_PATH_MAX]; // as a program names it: "lib/libfoo.so"
    uint8_t hash[32];             // of the content
    size_t size;
    struct handle memory; // not writable by anyone; the same for equal content
};

struct vx_images {
    struct vx_image image[VX_IMAGES_MAX];
    unsigned count;
};

// Adds a file under a path, copying it into executable Memory unless equal
// content is there already. Needs MINT_EXEC. A path already there is VX_BUSY.
enum vx_status vx_images_add(struct vx_images *images, struct handle self, const char *path,
                             const void *bytes, size_t size);
// Adds executable Memory somebody else made under a path; size is the file's.
// The handle is consumed, also on failure. A path already there is VX_BUSY, and
// a handle that is not steady Memory of that size (vx_memory_steady) VX_INVALID.
enum vx_status vx_images_put(struct vx_images *images, struct handle self, const char *path,
                             struct handle memory, size_t size);
struct ns;
// Takes from the namespace what a launch of the program at path needs: its
// memory(exec), and lib/ld and lib/*.so as /lib serves them. Images are named by
// their path without the leading '/'; what is there already is left. A program
// that is static needs no /lib. Answers as the ns calls do (<ns/ns.h>).
int32_t vx_images_from_ns(struct vx_images *images, struct handle self, struct ns *ns,
                          const char *path);
const struct vx_image *vx_images_find(const struct vx_images *images, const char *path);
void vx_images_close(struct vx_images *images);

// ---- launching (system §7.1) ----

#define VX_LAUNCH_GRANTS 16
#define VX_LAUNCH_NS 32
#define VX_LAUNCH_FDS 8

// A member of the program's namespace: a capability mounted at path.
struct vx_ns_grant {
    struct handle handle; // a badge or endpoint; stays the caller's, needs GRANT
    const char *path;     // where it is mounted
    const char *subpath;  // under its root; null for the root
    bool create;          // takes what is created at the mount point
};

struct vx_program {
    // The program: its bytes, or (elf null) the path it has in images.
    const void *elf; // a static PIE, or a dynamic program
    size_t elf_size;
    const char *image;
    const char *name;        // the first argument
    const char *const *args; // the others
    uint32_t arg_count;
    uint32_t authorities, max_priority;
    uint64_t budget_pages;
    // Of the first thread; 0: priority 5 and 16 pages of stack.
    uint32_t priority, stack_pages;
    const struct vx_grant_spec *grants;
    uint32_t grant_count; // at most VX_LAUNCH_GRANTS
    // What each grant is called among those of its type: a name for each, or
    // null for none at all.
    const char *const *grant_names;
    // The namespace, in union order; the working directory in it (null: "/"),
    // and whether it takes no further mount.
    const struct vx_ns_grant *ns;
    uint32_t ns_count;
    const char *cwd;
    bool sealed;
    struct handle export;    // the endpoint it serves, or none; stays the caller's
    const struct handle *fd; // stdio capabilities, by descriptor; zero: none
    uint32_t fd_count;
    // For a dynamic program: ld under VX_IMAGE_LOADER, and under "lib/" what it
    // may load. The program's own file is shared like theirs.
    struct vx_images *images;
    // The domain is made, loaded and granted, and no thread of it runs yet: where
    // a launcher binds its faults, watches its end and lists it. A status other
    // than VX_OK stops the launch.
    enum vx_status (*started)(void *ctx, struct handle domain);
    void *ctx;
    // Set: an exit-record page is made, granted, and handed back here, to read
    // with vx_exit_read and to close.
    struct handle *status;
    // Set (with status): the Signal that says a note is queued is made, its
    // waiting side granted (VX_START_NOTES), and handed back here for
    // vx_note_post, to close.
    struct handle *notes;
};
// status and notes are set before `started` is called, so that it can hand
// copies on (vx_proc_register); a failed launch leaves them empty.

// Makes the domain, loads the image W^X from here (for a dynamic program ld, at
// a random place, which then loads the program), writes the startup block,
// grants the handles (and the domain's own, VX_START_SELF) and starts one
// thread. `self` is the caller's domain. Code is mapped from the file's
// executable Memory, so launching from images needs no MINT_EXEC; bytes in p->elf
// do. On failure nothing is left running; *why, if given, says which step
// failed.
enum vx_status vx_launch(struct handle self, const struct vx_program *program,
                         struct handle *domain, const char **why);

// Sleeps until the domain is dead (domain_watch, needing INSPECT on it) or the
// deadline passes, and gives its end. VX_TIMED_OUT leaves it running.
enum vx_status vx_wait_dead(struct handle domain, uint64_t deadline, struct vx_domain_status *out);

// ---- notes and registration (system §7.2, §7.3) ----

// Queues a note (cut at VX_NOTE_MAX) for a program launched with status and
// notes. One that has not called vx_notify is ended with the note as its exit
// message, which needs DOMAIN_KILL on domain. VX_WOULD_BLOCK: VX_NOTES are
// already queued.
enum vx_status vx_note_post(struct handle self, struct handle domain, struct handle status,
                            struct handle notes, const char *text, size_t length);
// The program has called vx_notify.
bool vx_note_handled(struct handle self, struct handle status);

// Registers a program the caller launched with the launcher (a write of its
// domain to /proc, §7.3), so that its faults are recorded and it is listed, may
// be killed and takes notes as part of the caller's process group. Called from
// vx_program.started, with copies of what vx_launch made. notes may be none.
// Answers as the ns calls do (<ns/ns.h>).
int32_t vx_proc_register(struct ns *ns, const char *name, struct handle domain,
                         struct handle status, struct handle notes);

// The one exit record (system §7.2): the kernel's code and cause, and the
// message the program left in its status page.
#define VX_EXIT_NOTE 4u // ended by a note it did not handle
struct vx_exit {
    uint64_t code;
    uint32_t cause; // enum vx_cause, or VX_EXIT_NOTE
    char message[VX_EXIT_MESSAGE_MAX + 1];
};
// status may be none: then the message is empty. VX_WOULD_BLOCK while the
// domain lives.
enum vx_status vx_exit_read(struct handle self, struct handle domain, struct handle status,
                            struct vx_exit *out);
