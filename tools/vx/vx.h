// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <modfile/modfile.h>

[[noreturn]] void die(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
void *xalloc(size_t n);
// A new string. Strings vx makes live until it exits.
char *fmt(const char *format, ...) __attribute__((format(printf, 1, 2)));

struct list {
    char **v;
    size_t n, cap;
};
void push(struct list *l, const char *s);
void push_all(struct list *l, const struct list *from);
void sort_list(struct list *l);

// The whole file with a NUL after it, or nullptr if it cannot be opened.
char *read_file(const char *path, size_t *size);
// Writes through a temporary name, and not at all if the bytes are the same.
void write_file(const char *path, const void *data, size_t size);
void make_dirs(const char *path); // the directories above path
bool exists(const char *path);
// Every file under dir with the suffix, sorted, relative to dir.
void find_files(struct list *out, const char *dir, const char *suffix);

struct module {
    struct mod mod;
    const char *dir; // relative to the root, "lib/rt"
    struct module *deps[MOD_DEPS];
    int depth;        // longest chain of deps below it
    int mark;         // for walks
    uint8_t hash[32]; // interface hash
    bool hashed;
};

struct graph {
    struct module *m[512];
    size_t n;
    struct module *order[512]; // dependencies before users
};

void load_graph(struct graph *g);
// m and everything it depends on, users before dependencies.
size_t closure(struct module *m, struct module **out);
const uint8_t *interface_hash(struct module *m);

struct tools {
    const char *root; // absolute
    const char *clang, *ld, *lld_link, *ar, *format;
    const char *clang_version, *lld_version;
};

struct config {
    struct tools tools;
    struct graph graph;
    const char *variant;   // "debug" or "release"
    bool control;          // boot: the run that must be judged a failure
    bool slots;            // boot: the slot scenarios instead
    bool exit;             // boot: a milestone's exit, the timed scenarios too
    const char *build_dir; // absolute
    // Where a boot run writes its disks and logs, when it is not with the
    // build's output: runs side by side each have their own.
    const char *run_dir;
    unsigned arches;
};

// Child processes. All are killed if vx is interrupted.
int spawn(char *const argv[], int out_fd, int err_fd);
int wait_any(int *status);
void kill_child(int pid);
// A fork that is a child like a spawned one: an interrupted vx asks it to end,
// and it ends its own children.
int fork_worker(void);
int wait_child(int pid); // its exit status, or -1
void run_checked(const struct list *argv);
char *capture(const struct list *argv);

// Writes the headers and manual pages of every module's interface files
// (lib/idl) under build_dir.
void generate_interfaces(struct config *c);
// Where a module's generated headers are included from.
const char *interface_include(const struct config *c, const struct module *m);

void build_all(struct config *c);
void build_tests(struct config *c, struct list *exes);
void test_probes(struct config *c);
const char *out_dir(const struct config *c, const char *arch, const char *env,
                    const struct module *m);
const char *image_path(const struct config *c, const char *arch, const char *env,
                       const struct module *m);

// Every scenario of the architectures asked for, side by side (VX_JOBS).
int boot(struct config *c);
// Where boot runs write.
const char *run_dir(const struct config *c);
// The scenarios that are the faults of remote-loop §8, alone (R11).
int boot_faults(struct config *c, const char *arch);
// The root of the tree, which ./vx runs vx in.
const char *tree_root(void);
// The files of a slot as built from this tree, with the manifests of the system,
// or of a boot scenario of that name. Returns the build's stamp.
struct remote_file;
char *update_files(struct config *c, const char *arch, const char *scenario,
                   struct remote_file *out);
void update_loader_file(struct config *c, const char *arch, struct remote_file *out);
// What a real node's image holds of its own (M05-1 §3.4).
struct node_contents {
    uint8_t key[32];   // the node's private key
    const char *trust; // the trust list
    const char *net;   // the network settings; null: none
    // devmgr has its drivers' DMA go astray after 30 s (a debug build).
    bool stray;
    // Its disk drivers say what they would write and write nothing (M07-1).
    bool dry;
    // Its ESP service stops an update after the step its tries= names, for the
    // power to be cut there (a debug build; M07-1, M05-3 §4.1).
    bool cuts;
    // For an ESP that is there, at an installed machine's capacities: no disk
    // image is made, and the image path gets the record partition's contents.
    bool installed;
};
// This tree's system as a disk image (platform §3.6) at image_path, and its
// ESP's files as a tree under esp_dir (null: not wanted).
// The update in dir but for gate, which the boot image in `other` then lacks.
void without_gate(const char *dir, const char *other);
void node_disk(struct config *c, const char *arch, const struct node_contents *node,
               const char *image_path, const char *esp_dir);
// What the update scenario's new loader has past the one that boots.
#define LOADER_MARK "vx: a loader sent by update-loader"
int check(struct config *c);
int telemetry(int argc, char **argv);
