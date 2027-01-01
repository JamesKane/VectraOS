// SPDX-License-Identifier: BSD-2-Clause
// R11: a change to the remote set runs the faults of remote-loop §8 in QEMU
// before it is pushed (platform §4.6). "Changed" is judged by content: the
// kernel and the boot image's members of the set (keep_set_digest), against the
// sets that have passed before on this host and the node's committed base's. A
// build of the same sources gives the same bytes, so a change elsewhere in the
// tree owes nothing. `--no-faults` pushes without them. It is no merge gate
// (decision 14).
#include <sys/wait.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include "keep.h"
#include "ops.h"

bool no_faults;

static unsigned elf_arch(const uint8_t *e, size_t n)
{
    if (n < 20 || memcmp(e, "\177ELF", 4) != 0)
        return 0;
    unsigned machine = e[18] | (unsigned)e[19] << 8;
    return machine == 183 ? ARCH_ARM64 : machine == 62 ? ARCH_AMD64 : 0;
}

static unsigned arch_of(const struct remote_file *kernel, const struct remote_file *bootfs)
{
    if (kernel)
        return elf_arch(kernel->data, kernel->size);
    struct bootimg_entry e;
    for (uint32_t i = 0; bootimg_entry(bootfs->data, bootfs->size, i, &e); i++) {
        unsigned arch = elf_arch(e.data, e.size);
        if (arch)
            return arch;
    }
    return 0;
}

void faults_gate(const char *node, const struct remote_file *kernel,
                 const struct remote_file *bootfs)
{
    // The harness's own pushes, to the nodes it boots: never again from there.
    if ((!kernel && !bootfs) || getenv("VX_IN_HARNESS"))
        return;
    char set[KEEP_HEX];
    if (!keep_set_digest(kernel ? kernel->data : nullptr, kernel ? kernel->size : 0,
                         bootfs ? bootfs->data : nullptr, bootfs ? bootfs->size : 0, set))
        die("refused: the boot image cannot be read");
    const char *faults = fmt("%s/faults", remote_home());
    if (!keep_faults_needed(faults, fmt("%s/base/%s", remote_home(), node), set))
        return;
    if (no_faults) {
        fprintf(stderr, "vx: the remote set changed; its faults are not run (--no-faults)\n");
        return;
    }
    unsigned arch = arch_of(kernel, bootfs);
    if (!arch)
        die("refused: which arch these files are for cannot be told; --no-faults pushes them");
    struct config *c = tree_config();
    const char *name = arch == ARCH_ARM64 ? "arm64" : "amd64";
    printf("vx: the remote set changed: running the faults of remote-loop §8 in QEMU (%s) before "
           "the push; --no-faults skips them\n",
           name);
    fflush(stdout);
    // In a process of its own: the harness changes the environment.
    int pid = fork();
    if (pid < 0)
        die("cannot fork");
    if (!pid) {
        c->arches = arch;
        build_all(c);
        // QEMU runs this tree, so the files must be what it builds.
        struct remote_file file[REMOTE_SLOT_FILES];
        (void)update_files(c, name, nullptr, file);
        char built[KEEP_HEX];
        if (!keep_set_digest(kernel ? file[1].data : nullptr, kernel ? file[1].size : 0,
                             bootfs ? file[2].data : nullptr, bootfs ? file[2].size : 0, built) ||
            strcmp(built, set))
            die("refused: the remote set pushed is not what this tree builds, so QEMU cannot try "
                "it; --no-faults pushes it");
        c->variant = "debug"; // the faults are provoked by what only a debug build has
        build_all(c);
        int status = boot_faults(c, name);
        fflush(stdout);
        _exit(status);
    }
    if (wait_child(pid))
        die("refused: the faults of remote-loop §8 did not pass; nothing was pushed");
    if (!keep_faults_passed(faults, set))
        fprintf(stderr, "vx: the pass cannot be recorded; the faults will run again\n");
}
