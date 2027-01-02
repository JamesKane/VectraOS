// SPDX-License-Identifier: BSD-2-Clause
// Booting under QEMU and judging the run (M00-1 §3.8, platform §4.6).
#include <remoteset/remoteset.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ftw.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <fat32/fat32.h>
#include <image/image.h>
#include <sha256/sha256.h>
#include <slot/slot.h>
#include "gatetest.h"
#include "importtest.h"
#include "looptest.h"
#include "netpeer.h"
#include "v6peer.h"
#include "remote.h"
#include "vx.h"

static const char *find_first(const char *variable, const char *const *paths)
{
    const char *given = getenv(variable);
    if (given && *given)
        return given;
    for (; *paths; paths++) {
        if (exists(*paths))
            return *paths;
    }
    die("not found; set %s", variable);
}

static struct module *module_named(struct config *c, const char *name)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        if (!strcmp(c->graph.m[i]->mod.name, name))
            return c->graph.m[i];
    }
    die("no module %s", name);
}

static const uint8_t *load(const char *path, size_t *size)
{
    const uint8_t *data = (const uint8_t *)read_file(path, size);
    if (!data)
        die("boot file missing: %s", path);
    return data;
}

// CORES is what QEMU is given, and all of them must come up.
enum { SLOT_FILES = 4, TESTS_MAX = 128, CORES = 4 };

// A program the check userboot launches: a static user module under tests/m2 or
// m3. Those under tests/m3/svc are the launcher's to start.
static bool is_launched(const struct module *m, const char *arch)
{
    unsigned bit = !strcmp(arch, "arm64") ? ARCH_ARM64 : ARCH_AMD64;
    return (!strncmp(m->dir, "tests/m2/", 9) || !strncmp(m->dir, "tests/m3/", 9)) &&
           strncmp(m->dir, "tests/m3/svc/", 13) != 0 && m->mod.kind == MOD_STATIC &&
           (m->mod.envs & ENV_USER) && (m->mod.arches & bit);
}

// Every one of them said it passed: a program left out is not a pass.
static const char *missing_test(struct config *c, const char *arch, const char *log)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.m[i];
        if (is_launched(m, arch) && !strstr(log, fmt("vx-check: test.%s pass", m->mod.name)))
            return fmt("test program %s did not report a pass", m->mod.name);
    }
    // The first program's own check of real hardware, likewise.
    if (!strstr(log, "vx-check: hardware.wired-line pass"))
        return "no wired interrupt was taken";
    if (!strstr(log, "vx-check: hardware.ports pass"))
        return "no I/O ports were checked";
    if (strcmp(arch, "arm64") == 0 && !strstr(log, "vx-check: hardware.iommu pass"))
        return "the SMMU did not come up";
    if (strcmp(arch, "arm64") == 0 && !strstr(log, "vx-check: hardware.message pass"))
        return "no message interrupt arrived";
    if (!strstr(log, "vx-check: devmgr.discovery pass"))
        return "the device manager found no devices";
    if (!strstr(log, "vx-check: devmgr.acpi pass"))
        return "the host bridges' windows are not known from ACPI";
    if (!strstr(log, "vx-check: virtio-blk.read pass"))
        return "the virtio disk was not read";
    if (!strstr(log, "vx-check: m3.port.disk pass") ||
        !strstr(log, "vx-check: m3.port.restart pass"))
        return "the disk's port did not serve, or did not come back";
    if (!strstr(log, "vx-check: m3.port.net pass"))
        return "no frame went out and came back by the network card's port";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: m3.port.hang pass"))
        return "a silent driver was not ended and started again";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: m3.port.kill pass"))
        return "a killed driver's requests did not come back, or it did not";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: m3.port.unplug pass"))
        return "an unplugged device's client was not told, or its name stayed";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: trace.clock pass"))
        return "no kernel sample fell between a program's two marks";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: driver.confined pass"))
        return "no driver found itself confined to its grant";
    if (strcmp(c->variant, "release") && !strstr(log, "vx-check: m3.port.deadline pass"))
        return "a request a device never answered did not end at its deadline";
    if (strcmp(arch, "arm64") == 0 && (!strstr(log, "vx-check: iommu.outside pass") ||
                                       !strstr(log, "vx-check: iommu.readonly pass") ||
                                       !strstr(log, "vx-check: iommu.recovered pass")))
        return "a DMA fault was not stopped and reported";
    if (strcmp(arch, "arm64") == 0 && strcmp(c->variant, "release") &&
        !strstr(log, "vx-check: m3.port.stray pass"))
        return "a running driver's stray DMA did not fail its request and reset the device";
    return nullptr;
}

// What is wrong with a slot of a test image.
enum damage {
    WHOLE,
    BAD_MANIFEST, // a byte of the manifest flipped
    BAD_KERNEL,   // listed by the manifest, but no kernel
    STAGE_RETURNS,
    STAGE_HANGS,
    // The two for what the loader reads of a file (M05-3 §3.6).
    MANIFEST_CUT, // its size field says more than the file holds
    SHORT_KERNEL, // the file a byte shorter than the manifest says
};

// A boot of a prepared image (M1 exit criteria; platform §4.2, §4.6).
struct scenario {
    const char *name;
    struct slot_record record[2]; // the two copies; seq 0 for the usual one
    bool torn;                    // the second copy's write was cut
    enum damage damage[2];
    const char *cmdline[2]; // null for the usual one
    bool exact;             // files as long as their contents, as M1 made them
    bool junk;              // what follows a slot file's contents is not zeros
    char slot;              // that must come up in the end
    bool panics;            // a boot before the last one panics
    bool faults;            // one of remote-loop §8's, which a push may owe (R11)
    bool one_sector;        // the run writes the older record copy and no more
    const char *expect[16]; // more that the log must hold
    // Both must be there, the second after the first; null: none.
    const char *in_order[2];
    const char *arch;    // the one it is for, null for both
    const char *cpu;     // null for the usual processor
    const char *machine; // null for the usual one
    // Time counted in instructions, which makes the longest masked section a
    // property of the kernel and not of the emulator: it may not pass this. It
    // boots the first program alone. With the test programs in it, arm64 reads
    // tens of milliseconds: -icount's clock counts every core's instructions,
    // and the emulator changes core after a broadcast TLB flush, inside our
    // masked section. So what must be timed goes in the first program.
    uint64_t masked_limit_ns;
    // A boot of the system's own userboot, with the manifests of services/ and
    // of tests/m3/scenarios/<this> or tests/m5/scenarios/<this>.
    const char *system;
    bool node;            // a real node's image: no program of tests/
    enum fault fault;     // made by the host, whose end ends the run (remote-loop §8)
    bool fixed_nic;       // the card has no reset of its own (amd64)
    bool node_files;      // the image has vectra\node (M05-1 §3.4)
    const char *settings; // the node file `net` (M05-1 §3.4); null: none
    bool six;             // gate is reached over IPv6 too (tools/vx/v6peer.c)
    bool fails;           // the system is to stop with an error: expect says which
    bool resets;          // it is to reset the machine, which ends the run
    bool no_rng;          // the machine has no virtio-rng
    // It sits out a timeout of the system's: run at a milestone's exit
    // (--exit), or by name (VX_SCENARIO) where what it tests is what a step
    // puts at risk.
    bool timed;
    // The run ends when the log holds every line of `expect`: the guest only
    // waits, so that no time it allows for decides the result.
    bool until_seen;
    // The user network forwards to it and from it (M5), and vx is its peer.
    bool network;
    // A node with a key that trusts the host, which vx talks to (M05-1).
    bool gate;
    // With gate: the node imports a directory the host serves (services §3.3).
    bool import;
    const char *mark; // an extra file of the image, so that an update differs
    // The node is updated over the wire and reboots (M05-3): 1 the host
    // commits, 2 it does not and the node falls back, 3 the other ways a trial
    // ends (trialtest.c). The run ends with the host.
    int update;
    // With gate: the remote loop (M05-2, M05-4), whose host runs beside the
    // console, through the warm boots.
    bool loop;
    // Its command line asks a debug kernel for what a release one has not.
    bool debug_only;
    unsigned adopts; // how often a unit is to be adopted across its warm boots
    // The boot disk's backup partition table is whole and says otherwise than
    // the primary: firmware leaves that as it is (M07-1 §7).
    bool backup_differs;
    bool unchanged; // not one byte of the boot disk may differ after the run
};

#define RECORD(n, a, g, s, t)                                                                      \
    {.seq = n,                                                                                     \
     .active = a,                                                                                  \
     .good = g,                                                                                    \
     .state = s,                                                                                   \
     .tries = t,                                                                                   \
     .mode = SLOT_CONFIRMED,                                                                       \
     .other = SLOT_NO_OTHER}
#define ON_A RECORD(2, SLOT_A, SLOT_A, SLOT_COMMITTED, 0)
#define TRIAL_A(tries) RECORD(2, SLOT_A, SLOT_B, SLOT_TRIAL, tries)

static const struct scenario scenarios[] = {
    {.name = "boot from b", .record = {RECORD(2, SLOT_B, SLOT_B, SLOT_COMMITTED, 0)}, .slot = 'b'},
    {.name = "corrupt manifest", .record = {ON_A}, .damage = {BAD_MANIFEST}, .slot = 'b'},
    {.name = "boot stage returns",
     .faults = true,
     .record = {ON_A},
     .damage = {STAGE_RETURNS},
     .slot = 'b',
     .expect = {"the boot stage returned"}},
    {.name = "boot stage hangs",
     .timed = true,
     .faults = true,
     .record = {TRIAL_A(1)},
     .damage = {STAGE_HANGS},
     .slot = 'b'},
    // The stage's own failures return to the loader too.
    {.name = "boot stage panics",
     .faults = true,
     .record = {ON_A},
     .cmdline = {"test.stage=panic\n"},
     .slot = 'b',
     .panics = true,
     .expect = {"panic: boot: asked to by test.stage", "the boot stage returned",
                "slot b is not known to work"}},
    // Counting a try writes one sector of the record's partition and, where the
    // firmware keeps no variables on the disk, nothing else.
    {.name = "a try is one sector", .record = {TRIAL_A(3)}, .slot = 'a', .one_sector = true},
    {.name = "no kernel",
     .faults = true,
     .record = {TRIAL_A(2)},
     .damage = {BAD_KERNEL},
     .slot = 'b',
     .expect = {"the kernel is refused"}},
    {.name = "kernel that dies",
     .faults = true,
     .record = {TRIAL_A(1)},
     .cmdline = {"test.panic=early\n"},
     .slot = 'b',
     .panics = true},
    {.name = "tries used up", .record = {TRIAL_A(0)}, .slot = 'b'},
    {.name = "record write cut",
     .record = {RECORD(1, SLOT_B, SLOT_B, SLOT_COMMITTED, 0), ON_A},
     .torn = true,
     .slot = 'b'},
    {.name = "panic record",
     .record = {ON_A},
     .cmdline = {"trace=1 panic.reset=1 test.panic=once\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"the last boot died on core", "vx-check: panic.record-handed-on pass",
                "trace events"}},
    // A panic with the disk being written: the quiesce list runs, and the boot
    // after it is whole (M4).
    {.name = "panic with traffic",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=driven\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"vectra: quiesce: 004 sets", "the last boot died on core",
                "vx-check: m3.port.disk pass", "vx-check: m3.port.net pass"}},
    // The kernel reaching into the first program: PAN, PXN and SMEP stop it.
    {.name = "kernel reads user memory",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=user-read\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"the last boot died on core 0: exception 4, syndrome 9600000f"},
     .arch = "arm64"},
    // QEMU's Ivy Bridge has neither SMAP nor UMIP: a processor that has them.
    {.name = "kernel reads user memory, user asks for the tables",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=user-read\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"the last boot died on core 0: exception 14, error 1 at",
                "vx-check: cpu.umip pass"},
     .arch = "amd64",
     .cpu = "IvyBridge,+smap,+umip"},
    // With the mapping and handle tables filled, work stays in steps.
    {.name = "bounded work",
     .record = {ON_A},
     .slot = 'a',
     .expect = {"vx-check: kernel.full-tables pass"},
     .masked_limit_ns = 5000000},
    {.name = "kernel runs user memory",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=user-exec\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"the last boot died on core 0: exception 4, syndrome 8600000f"},
     .arch = "arm64"},
    {.name = "kernel runs user memory",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=user-exec\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"the last boot died on core 0: exception 14, error 11"},
     .arch = "amd64"},
    // What the loader reads of files that have a fixed size (M05-3 §3.6). Every
    // other image here has them; these are the cases at the edges.
    {.name = "files of exact size", .record = {ON_A}, .exact = true, .slot = 'a'},
    {.name = "junk after contents, no command line",
     .record = {ON_A},
     .cmdline = {""},
     .junk = true,
     .slot = 'a'},
    {.name = "manifest longer than its file",
     .record = {ON_A},
     .damage = {MANIFEST_CUT},
     .slot = 'b',
     .expect = {"slot a has no valid manifest"}},
    {.name = "a short file",
     .record = {ON_A},
     .damage = {SHORT_KERNEL},
     .slot = 'b',
     .expect = {"slot a: kernel.elf does not match its manifest"}},
};

// The launcher's own (M3 exit criteria): run by a plain boot after the checks.
static const struct scenario launcher_scenarios[] = {
    // The Sky1's way in: firmware at EL2 and PSCI by SMC, so that the kernel
    // drops to EL1; on a processor with the traps that drop clears; and GICv4
    // redistributors, 256 KiB apart. It panics once: the reset is asked for with
    // the other cores off, and so is the power off at the second boot's end.
    {.name = "firmware at EL2, GICv4",
     .record = {ON_A},
     .cmdline = {"panic.reset=1 test.panic=once\n"},
     .slot = 'a',
     .panics = true,
     .expect = {"boot: firmware is at EL2"},
     .in_order = {"vectra: 3 of 3 other cores off", "the last boot died on core"},
     .arch = "arm64",
     .cpu = "max",
     .machine = "virt,gic-version=4,virtualization=on,iommu=smmuv3"},
    {.name = "launcher: supervision",
     .timed = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "supervision",
     .expect = {"vx-check: m3.launcher.silent-killed pass", "testsvc: took its shutdown line",
                "launcher: all is stopped", "vx-check: m3.launcher.child-crash-record pass",
                "vx-check: m3.launcher.post-ends-with-server pass"},
     // The one that uses it starts only once the silent one was killed.
     .in_order = {"launcher: mute never answered", "testsvc: muteuser starts"}},
    // The gate is on (test.unconfirmed). The refusal comes before the 30 s it
    // would take with no beat at all: beats were sent, and stopped with the
    // member.
    {.name = "launcher: hung remote member",
     .timed = true,
     .record = {ON_A},
     .cmdline = {"test.unconfirmed\n"},
     .slot = 'a',
     .system = "hung",
     .until_seen = true,
     .expect = {"testsvc: stops answering",
                "vectra: watchdog: not refreshed, no heartbeat from the supervisor"}},
    {.name = "launcher: bad manifest",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "bad-manifest",
     .fails = true,
     .expect = {"launcher: manifests/broken:3: unknown directive 'frobnicate'",
                "vx-check: userboot.exit fail"}},
    // devmgr ends with its drivers at their devices: the launcher resets, and
    // the quiesce list it left runs first (drivers §4.6).
    {.name = "launcher: hardware service dies",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "hwdies",
     .resets = true,
     .expect = {"launcher: reset: devmgr cannot go on", "vectra: quiesce: 004 sets"}},
    // acpid's death, and its never ending: the host windows are unknown and the
    // drivers start all the same (M06-1 §7).
    {.name = "launcher: acpid dies",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "acpidies",
     .expect = {"devmgr: segment 0: host windows unknown: no answer from acpid",
                "virtio-net: link up"}},
    {.name = "launcher: acpid hangs",
     .timed = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "acpihangs",
     .expect = {"devmgr: acpid did not end",
                "devmgr: segment 0: host windows unknown: no answer from acpid",
                "virtio-net: link up"}},
    // net (M5): DHCP, TCP out to the user network's echo (guestfwd), TCP in
    // from vx (hostfwd), and net's restart.
    {.name = "launcher: net",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "net",
     .network = true,
     .settings = "# read at net's start\nstatic6 fd00:7665::15/64\n",
     .expect = {"vx-check: m5.net.dhcp pass", "vx-check: m5.net.connect pass",
                "vx-check: m5.net.refused pass", "vx-check: m5.net.isolation pass",
                "vx-check: m5.net.listen pass", "vx-check: m5.net.restart pass",
                "vx-check: m5.net.hangup pass", "vx-check: m5.net.card pass",
                "vx-check: m5.net.settings pass", "vx-check: m5.net.tcp6 pass",
                "vx-check: m5.net.udp pass", "vx-check: m5.net.loopback pass",
                "vx-check: m5.net.cs pass", "vx-check: m5.net.dns pass",
                "net: net0's driver is gone"}},
    // A node file reaches the one service whose manifest names it, and a
    // per-client server reads its caller's grant words (M05-1 S6, S8, S9).
    {.name = "launcher: node files and grant words",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "node",
     .node_files = true,
     .expect = {"vx-check: m5.node.key pass", "vx-check: m5.node.not-given pass",
                "vx-check: m5.node.trust-written pass", "vx-check: m5.grant.none pass",
                "vx-check: m5.grant.words-after-restart pass"}},
    // Warm boot (M5; platform §4.4): refusals, the jump into a new kernel and
    // boot image, and what it hands on; then the three ways an unconfirmed
    // system goes: confirmed, past its deadline, or panicked (§4.2).
    {.name = "launcher: warm boot",
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "warm",
     .node_files = true,
     .expect = {"vx-check: m5.warm.stamp-refused pass", "vx-check: m5.warm.accepted pass",
                "vectra: warm boot 1", "vx-check: m5.warm.node-files pass",
                "vx-check: m5.warm.drivers pass", "vx-check: m5.warm.confirmed pass",
                "vx-check: m5.warm.no-watchdog pass", "devmgr: bus mastering off on",
                "vx-check: m5.warm.devmgr-refused pass"}},
    {.name = "launcher: warm boot, deadline",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "warm-deadline",
     .node_files = true,
     .resets = true,
     // The launcher's line, not the program's: the reset may come before the
     // program has said anything more.
     .expect = {"vectra: warm boot 1", "launcher: to be confirmed within 3 s",
                "launcher: not confirmed by the deadline: resetting"}},
    {.name = "launcher: warm boot, panic",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "warm-panic",
     .node_files = true,
     .panics = true,
     .resets = true,
     .expect = {"vectra: warm boot 1", "panic: test.panic: provoked"}},
    // A confirm stops a warm boot's deadline and nothing more: it is never
    // committed, so its panic still resets (platform §4.2).
    {.name = "launcher: warm boot, confirmed, panic",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "warm-commit-panic",
     .node_files = true,
     .panics = true,
     .resets = true,
     .expect = {"vectra: warm boot 1", "vx-check: m5.warm.committed pass",
                "panic: test.panic: driven"}},
    // gate stops answering when what it needs does (M05-1 §4.2): a program that
    // hangs stands in for factotum, then for net.
    {.name = "launcher: gate, factotum hung",
     .timed = true,
     .record = {ON_A},
     .cmdline = {"test.unconfirmed\n"},
     .slot = 'a',
     .system = "factotum-hung",
     .node_files = true,
     .until_seen = true,
     .expect = {"testsvc: stops answering", "gate: a service it needs does not answer",
                "vx-check: m5.gate.silent pass",
                "vectra: watchdog: not refreshed, no heartbeat from the supervisor"}},
    {.name = "launcher: gate, net hung",
     .timed = true,
     .record = {ON_A},
     .cmdline = {"test.unconfirmed\n"},
     .slot = 'a',
     .system = "net-hung",
     .node_files = true,
     .until_seen = true,
     .expect = {"testsvc: stops answering", "gate: a service it needs does not answer",
                "vx-check: m5.gate.silent pass",
                "vectra: watchdog: not refreshed, no heartbeat from the supervisor"}},
    // No entropy source (M05-1 §7): factotum is never ready, and says why. arm64
    // alone: amd64's boot stage refuses a processor without RDRAND.
    {.name = "launcher: no seed",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "seedless",
     .node_files = true,
     .no_rng = true,
     .until_seen = true,
     .arch = "arm64",
     .expect = {"factotum: no randomness", "launcher: factotum exited, code 2"}},
    // The remote loop's front door (M05-1): vx on the host, through hostfwd,
    // against gate and factotum (tools/vx/gatetest.c).
    // Update, trial, commit and fallback (M05-3), over gate, esp and the real
    // path: firmware, loader and the slot record.
    {.name = "launcher: update, committed",
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'b',
     .system = "update",
     .gate = true,
     .mark = "first\n",
     .update = 1,
     .expect = {"esp: update stage: ok", "launcher: this boot is confirmed"}},
    {.name = "launcher: update, falls back",
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'a',
     .system = "update",
     .gate = true,
     .mark = "first\n",
     .update = 2,
     .expect = {"esp: update stage: ok"}},
    // The other trial modes and ways back (platform §4.2, §4.3; M05-3 §3.3).
    {.name = "launcher: trial modes and rollback",
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'a',
     .system = "update",
     .gate = true,
     .mark = "first\n",
     .update = 3,
     .expect = {"launcher: esp: commit auto: ok", "launcher: esp: rollback: ok",
                "launcher: esp: other 9999: ok", "vectra: warm boot 1",
                "launcher: this boot is confirmed"}},
    // The fault list (remote-loop §8), those not shown above or by the slot
    // scenarios. The host's side of each is in tools/vx/gatetest.c.
    {.name = "fault: power cut at each step of update",
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'b',
     .system = "powercut",
     .gate = true,
     .mark = "first\n",
     .fault = POWER_CUT,
     .expect = {"esp: test: cut here, after step 1", "esp: test: cut here, after step 6"}},
    {.name = "fault: a boot image without gate, forced in",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'a',
     .system = "update",
     .gate = true,
     .fault = NO_GATE,
     .expect = {"vectra: slot b", "launcher: not confirmed by the deadline: resetting"}},
    {.name = "fault: kernel panics after the supervisor starts",
     .faults = true,
     .record = {RECORD(2, SLOT_B, SLOT_A, SLOT_TRIAL, 1)},
     .cmdline = {"\n", "test.panic=driven\n"},
     .slot = 'a',
     .system = "latepanic",
     .gate = true,
     .panics = true,
     .fault = LATE_PANIC,
     .expect = {"faultcheck: the kernel is to panic", "panic: test.panic: driven"}},
    {.name = "fault: NIC driver hangs",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "nichang",
     .gate = true,
     .fault = NIC_HANGS,
     .expect = {"devmgr: virtio-net is silent: ended", "faultcheck: the card is back"}},
    {.name = "fault: NIC driver refuses quiesce",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "nicrefuse",
     .gate = true,
     .fault = NIC_REFUSES,
     .expect = {"devmgr: virtio-net did not stop", "vectra: warm boot 1"}},
    // Nothing can stop its DMA: no unit, and no reset. The kernel refuses the
    // warm boot, and the machine is reset instead (R8; drivers §4.5).
    {.name = "fault: NIC driver refuses quiesce, card not resettable",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "nicrefuse",
     .gate = true,
     .fault = NIC_STUCK,
     .fixed_nic = true,
     .arch = "amd64",
     .expect = {"devmgr: virtio-net may still write",
                "launcher: the system is stopped: resetting"}},
    {.name = "fault: link dropped during push and commit",
     .timed = true,
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n", "\n"},
     .slot = 'b',
     .system = "linkdrop",
     .gate = true,
     .mark = "first\n",
     .fault = LINK_DROPS,
     .expect = {"launcher: this boot is confirmed"}},
    // No volume exists in M5 to be locked: the nearest is a node with no disk
    // service at all (R4, R5).
    {.name = "fault: no disk service",
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "nodisk",
     .gate = true,
     .fault = NO_DISK},
    // The NVMe driver's write gate and its reset (M07-1 §7), on a system that
    // was told what booted.
    {.name = "launcher: nvme gate",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "nvme-gate",
     .until_seen = true,
     .expect = {"nvme: VXBOOT: may write blocks 2048 to", "nvme: VXOTHER: writes nothing",
                "vx-check: m3.nvme.gate pass", "vx-check: m3.nvme.done pass"}},
    // Disks dry, and a partition table that cannot be trusted (M07-1 §7): the
    // system comes up, says what it found and writes nothing.
    {.name = "launcher: disks dry",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "node-dry",
     .until_seen = true,
     .unchanged = true,
     .expect = {"nvme: VXBOOT: would write blocks 2048 to",
                "esp: slot a, read-only: the disk takes no writes",
                "vx-check: m7.net.confined pass", "survey: done"},
     .debug_only = true},
    {.name = "launcher: backup partition table differs",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "none",
     .until_seen = true,
     .unchanged = true,
     .backup_differs = true,
     .expect = {"nvme: VXBOOT: writes nothing: ",
                "esp: slot a, read-only: the disk takes no writes"}},
    {.name = "launcher: gate",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "gate",
     .gate = true,
     .six = true,
     .expect = {"vx-check: m5.gate.no-grant pass", "vx-check: m5.gate.host-done pass",
                "vx-check: m5.gate.restarts pass", "factotum: ready, with the node key",
                "vx-check: m5.gate.no-import pass", "gate: refused"}},
    // Import, read, a peer that drops, redial, unimport (services §3.3).
    {.name = "launcher: import",
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "import",
     .gate = true,
     .import = true,
     .expect = {"vx-check: m5.import.refused pass", "vx-check: m5.import.reads pass",
                "vx-check: m5.import.redials pass", "vx-check: m5.import.unimport pass",
                "gate: import host: ready"}},
    // Push, run and warm boot over the network, in one run of QEMU
    // (tools/vx/looptest.c).
    {.name = "launcher: remote loop",
     .faults = true,
     .record = {ON_A},
     .cmdline = {"\n"},
     .slot = 'a',
     .system = "remote",
     .gate = true,
     .loop = true,
     .expect = {"vectra: warm boot 1", "gate: LISTENING on port", "vectra: warm BOOT 2",
                "launcher: this boot is confirmed", "vx-check: m5.loop.host-done pass",
                "launcher: push refused: manifests/pushed asks for a resource"}},
    // Reserved streams across a warm boot (M04-2 §4.1, §4.8): QEMU's IORT has no
    // such range, so a debug kernel is told to give one to the scratch disk and
    // the network card. Their drivers claim them; the next kernel adopts the
    // unit over kept memory, once here and twice in the remote loop.
    {.name = "launcher: warm boot, reserved streams",
     .record = {ON_A},
     .cmdline = {"test.rmr=100,200\n"},
     .slot = 'a',
     .system = "warm",
     .node_files = true,
     .arch = "arm64",
     .debug_only = true,
     .adopts = 1,
     .expect = {"vectra: test: stream 100 is given a reserved range",
                "vectra: test: stream 200 is given a reserved range", "vectra: warm boot 1",
                "vx-check: m5.warm.drivers pass", "vx-check: m5.warm.confirmed pass"}},
    {.name = "launcher: remote loop, reserved streams",
     .record = {ON_A},
     .cmdline = {"test.rmr=100,200\n"},
     .slot = 'a',
     .system = "remote",
     .gate = true,
     .loop = true,
     .arch = "arm64",
     .debug_only = true,
     .adopts = 2,
     .expect = {"vectra: warm boot 1", "vectra: warm BOOT 2", "vx-check: m5.loop.host-done pass"}},
    // The unit as the board's firmware leaves it (M04-2 §4.1), which QEMU's
    // never does: a debug kernel is told to enable it with every id bypassing,
    // and takes it over. The disk and network card then do DMA through it.
    {.name = "launcher: SMMU take-over",
     .record = {ON_A},
     .cmdline = {"test.takeover\n"},
     .slot = 'a',
     .arch = "arm64",
     .debug_only = true,
     .expect = {"vectra: test: the SMMU is left enabled", "is taken over",
                "vx-check: iommu.recovered pass"}},
};

struct slot_data {
    const uint8_t *data[SLOT_FILES];
    size_t size[SLOT_FILES];
    uint8_t manifest[MANIFEST_SIZE_MAX];
    size_t manifest_size;
};

static bool has_directive(const uint8_t *text, size_t n)
{
    bool start = true, comment = false;
    for (size_t i = 0; i < n; i++) {
        if (text[i] == '\n') {
            start = true;
            comment = false;
        } else if (start && text[i] == '#') {
            comment = true;
            start = false;
        } else if (!comment && text[i] != ' ') {
            return true;
        }
    }
    return false;
}

// The manifests in a directory, as "manifests/<name>": a file is "manifest" in
// a service's own directory, or "<name>.manifest" in a scenario's.
static void add_manifests(struct config *c, struct bootimg_file *files, size_t *count,
                          const char *dir)
{
    struct list found = {};
    const char *root = fmt("%s/%s", c->tools.root, dir);
    find_files(&found, root, ".manifest");
    for (size_t i = 0; i < found.n; i++) {
        if (*count > TESTS_MAX)
            die("too many files for the boot image");
        const char *name = fmt("manifests/%.*s", (int)(strlen(found.v[i]) - 9), found.v[i]);
        files[*count] = (struct bootimg_file){.name = name};
        files[*count].data = load(fmt("%s/%s", root, found.v[i]), &files[*count].size);
        // One of comments alone takes a service out of the scenario.
        if (has_directive(files[*count].data, files[*count].size))
            ++*count;
    }
}

// The directory of a scenario's manifests, from the root.
static const char *scenario_dir(struct config *c, const char *scenario)
{
    const char *m5 = fmt("tests/m5/scenarios/%s", scenario);
    const char *m7 = fmt("tests/m7/scenarios/%s", scenario);
    if (exists(fmt("%s/%s", c->tools.root, m7)))
        return m7;
    return exists(fmt("%s/%s", c->tools.root, m5)) ? m5 : fmt("tests/m3/scenarios/%s", scenario);
}

// The services' manifests, but for one the scenario has its own of, then the
// scenario's.
static void add_system_manifests(struct config *c, struct bootimg_file *files, size_t *count,
                                 const char *scenario)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.m[i];
        const char *path = fmt("%s/%s/manifest", c->tools.root, m->dir);
        if (strncmp(m->dir, "services/", 9) != 0 || !exists(path) ||
            exists(fmt("%s/%s/%s.manifest", c->tools.root, scenario_dir(c, scenario), m->mod.name)))
            continue;
        if (*count > TESTS_MAX)
            die("too many files for the boot image");
        files[*count] = (struct bootimg_file){.name = fmt("manifests/%s", m->mod.name)};
        files[*count].data = load(path, &files[*count].size);
        ++*count;
    }
    if (exists(fmt("%s/%s", c->tools.root, scenario_dir(c, scenario))))
        add_manifests(c, files, count, scenario_dir(c, scenario));
}

// The host's echo, for a network scenario's image to name its ports.
static struct netpeer peer;
// And where it serves a directory, for the import scenario.
static uint16_t import_port;

// ndb's base database (services §3.2), a scenario's own or the image's; and the
// ports of the host's echo, where there is one.
static void add_data(struct config *c, struct bootimg_file *files, size_t *count,
                     const char *scenario)
{
    const char *path = fmt("%s/%s/ndb", c->tools.root, scenario_dir(c, scenario));
    if (!exists(path))
        path = fmt("%s/services/ndb/common", c->tools.root);
    if (*count + 2 > TESTS_MAX)
        die("too many files for the boot image");
    files[*count] = (struct bootimg_file){.name = "etc/ndb/common"};
    files[*count].data = load(path, &files[*count].size);
    ++*count;
    if (import_port) {
        char *text = fmt("tcp!10.0.2.2!%u", import_port);
        files[(*count)++] =
            (struct bootimg_file){"etc/import", (const uint8_t *)text, strlen(text)};
    }
    if (peer.pid) {
        char *text = fmt("%u %u\n", peer.tcp6, peer.udp);
        files[(*count)++] =
            (struct bootimg_file){"etc/test/netports", (const uint8_t *)text, strlen(text)};
    }
}

// The drivers' records, which devmgr matches devices against.
static void add_driver_records(struct config *c, struct bootimg_file *files, size_t *count)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.m[i];
        const char *path = fmt("%s/%s/record", c->tools.root, m->dir);
        if (strncmp(m->dir, "drivers/", 8) != 0 || !exists(path))
            continue;
        if (*count > TESTS_MAX)
            die("too many files for the boot image");
        files[*count] = (struct bootimg_file){.name = fmt("drivers/%s", m->mod.name)};
        files[*count].data = load(path, &files[*count].size);
        ++*count;
    }
}

// For the warm boot scenarios: the image also holds, under warm/, the kernel and
// the boot image that a warm boot takes it to, which is this image without them
// and with warm/second to tell them apart.
static size_t add_warm(struct bootimg_file *files, size_t count, const uint8_t *kernel,
                       size_t kernel_size)
{
    if (count + 2 > TESTS_MAX)
        die("too many files for the boot image");
    files[count] = (struct bootimg_file){"warm/second", (const uint8_t *)"second\n", 7};
    size_t size = bootimg_write(nullptr, 0, files, count + 1);
    if (!size)
        die("the boot image cannot be written");
    uint8_t *image = xalloc(size);
    bootimg_write(image, size, files, count + 1);
    files[count] = (struct bootimg_file){"warm/kernel", kernel, kernel_size};
    files[count + 1] = (struct bootimg_file){"warm/bootfs", image, size};
    return count + 2;
}

#define STAMP_FILE "etc/stamp"

static void add_stamp(struct bootimg_file *files, size_t *count, const struct slot_data *slot,
                      const char *line)
{
    struct sha256 h;
    sha256_init(&h);
    sha256_update(&h, slot->data[0], slot->size[0]);
    sha256_update(&h, slot->data[1], slot->size[1]);
    sha256_update(&h, line, strlen(line) + 1);
    for (size_t i = 0; i < *count; i++) {
        uint64_t size = files[i].size;
        sha256_update(&h, files[i].name, strlen(files[i].name) + 1);
        sha256_update(&h, &size, sizeof size);
        sha256_update(&h, files[i].data, files[i].size);
    }
    uint8_t hash[32];
    sha256_final(&h, hash);
    uint64_t v = 0;
    for (int i = 0; i < 8; i++)
        v = v << 8 | hash[i];
    if (*count > TESTS_MAX)
        die("too many files for the boot image");
    char *text = fmt("%016llx", (unsigned long long)v);
    files[(*count)++] = (struct bootimg_file){STAMP_FILE, (const uint8_t *)text, strlen(text)};
}

static void fill_slot(struct config *c, const char *arch, const struct scenario *sc, int s,
                      struct slot_data *out)
{
    static const char *const names[SLOT_FILES] = {"boot.efi", "kernel.elf", "bootfs.img",
                                                  "cmdline"};
    enum damage damage = sc ? sc->damage[s] : WHOLE;
    const char *stage = damage == STAGE_RETURNS ? "stagereturn"
                        : damage == STAGE_HANGS ? "stagehang"
                                                : "stage";
    out->data[0] = load(image_path(c, arch, "efi", module_named(c, stage)), &out->size[0]);
    out->data[1] = load(image_path(c, arch, "kernel", module_named(c, "kernel")), &out->size[1]);
    if (damage == BAD_KERNEL) {
        out->data[1] = (const uint8_t *)"not a kernel";
        out->size[1] = 12;
    }
    // userboot, then the programs it launches.
    static struct bootimg_file programs[1 + TESTS_MAX];
    size_t count = 1;
    programs[0] = (struct bootimg_file){.name = "userboot"};
    bool system = sc && sc->system;
    programs[0].data =
        load(image_path(c, arch, "user", module_named(c, system ? "userboot" : "userboot-test")),
             &programs[0].size);
    for (size_t i = 0; i < c->graph.n; i++) {
        struct module *m = c->graph.m[i];
        if (!is_launched(m, arch) || (sc && sc->masked_limit_ns) || system)
            continue;
        if (count > TESTS_MAX)
            die("too many test programs");
        programs[count] = (struct bootimg_file){.name = m->mod.name};
        programs[count].data = load(image_path(c, arch, "user", m), &programs[count].size);
        count++;
    }
    // What the programs load, under paths: userboot leaves those alone.
    for (size_t i = 0; i < c->graph.n && !(sc && sc->masked_limit_ns); i++) {
        struct module *m = c->graph.m[i];
        unsigned bit = !strcmp(arch, "arm64") ? ARCH_ARM64 : ARCH_AMD64;
        bool loader = !strcmp(m->mod.name, "ld");
        // The services go where bootfs will serve programs from.
        bool service =
            (!strncmp(m->dir, "services/", 9) || !strncmp(m->dir, "drivers/", 8) ||
             !strncmp(m->dir, "tests/m3/svc/", 13) || !strncmp(m->dir, "tests/m5/svc/", 13)) &&
            m->mod.kind == MOD_STATIC && strcmp(m->mod.name, "userboot") != 0;
        if (!(m->mod.arches & bit) ||
            !(loader || service || m->mod.kind == MOD_SHLIB || m->mod.kind == MOD_PROGRAM))
            continue;
        if (sc && sc->node && !strncmp(m->dir, "tests/", 6))
            continue;
        if (count > TESTS_MAX)
            die("too many test programs");
        const char *path = loader                     ? "lib/ld"
                           : m->mod.kind == MOD_SHLIB ? fmt("lib/lib%s.so", m->mod.name)
                                                      : fmt("bin/%s", m->mod.name);
        programs[count] = (struct bootimg_file){.name = path};
        programs[count].data = load(image_path(c, arch, "user", m), &programs[count].size);
        count++;
    }
    if (!(sc && sc->masked_limit_ns)) {
        add_system_manifests(c, programs, &count, system ? sc->system : "boot");
        add_data(c, programs, &count, system ? sc->system : "boot");
        add_driver_records(c, programs, &count);
    }
    const char *line = sc && sc->cmdline[s] ? sc->cmdline[s]
                       : c->control         ? "test.control=panic\n"
                                            : "trace=1\n";
    // Tells one system from another for `status` and `commit` (M05-1 §3): over
    // all that boots. A file of the image, so a warm boot carries its own.
    if (sc && sc->mark) {
        programs[count] =
            (struct bootimg_file){"etc/mark", (const uint8_t *)sc->mark, strlen(sc->mark)};
        count++;
    }
    add_stamp(programs, &count, out, line);
    if (system && !strncmp(sc->system, "warm", 4))
        count = add_warm(programs, count, out->data[1], out->size[1]);
    out->size[2] = bootimg_write(nullptr, 0, programs, count);
    if (!out->size[2])
        die("the boot image cannot be written");
    uint8_t *bootfs = xalloc(out->size[2]);
    bootimg_write(bootfs, out->size[2], programs, count);
    out->data[2] = bootfs;
    if (sc && sc->loop && !s) {
        // The same boot image with its gate changed.
        struct bootimg_file *gate = nullptr;
        for (size_t i = 0; i < count; i++) {
            if (!strcmp(programs[i].name, "bin/gate"))
                gate = &programs[i];
        }
        if (!gate)
            die("no gate in the boot image");
        const uint8_t *was = gate->data;
        uint8_t *other = xalloc(gate->size);
        memcpy(other, was, gate->size);
        loop_patch(other, gate->size, "gate: listening on port", "gate: LISTENING on port");
        gate->data = other;
        size_t size = bootimg_write(nullptr, 0, programs, count);
        uint8_t *changed = xalloc(size);
        bootimg_write(changed, size, programs, count);
        gate->data = was;
        loop_keep(c, arch, out->data[1], out->size[1], bootfs, out->size[2], changed, size);
        free(changed);
        free(other);
    }
    out->data[3] = (const uint8_t *)line;
    out->size[3] = strlen(line);

    static struct manifest m;
    m = (struct manifest){.arch = !strcmp(arch, "arm64") ? MANIFEST_ARM64 : MANIFEST_AMD64,
                          .build = 1,
                          .count = SLOT_FILES};
    for (size_t i = 0; i < SLOT_FILES; i++) {
        snprintf(m.file[i].name, sizeof m.file[i].name, "%s", names[i]);
        m.file[i].size = out->size[i];
        struct sha256 hash;
        sha256_init(&hash);
        sha256_update(&hash, out->data[i], out->size[i]);
        sha256_final(&hash, m.file[i].sha256);
    }
    out->manifest_size = manifest_encode(&m, out->manifest, sizeof out->manifest);
    if (!out->manifest_size)
        die("the manifest cannot be written");
    if (damage == BAD_MANIFEST)
        out->manifest[out->manifest_size / 2] ^= 1;
}

char *update_files(struct config *c, const char *arch, const char *scenario,
                   struct remote_file *out)
{
    const struct scenario sc = {.system = scenario ? scenario : "none", .cmdline = {"trace=1\n"}};
    static struct slot_data slot;
    fill_slot(c, arch, &sc, 0, &slot);
    // A pushable image that lacks the remote set is not built (remote-loop R3).
    const char *lacking = remote_set_missing(slot.data[2], slot.size[2]);
    if (lacking)
        die("%s", lacking);
    for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++)
        out[i] = (struct remote_file){remote_slot_files[i], slot.data[i], slot.size[i]};
    struct bootimg_entry e;
    if (!bootimg_find(slot.data[2], slot.size[2], STAMP_FILE, &e))
        die("the boot image has no stamp");
    return fmt("%.*s", (int)e.size, (const char *)e.data);
}

void update_loader_file(struct config *c, const char *arch, struct remote_file *out)
{
    out->name = "loader";
    out->data = load(image_path(c, arch, "efi", module_named(c, "loader")), &out->size);
}

// The node files of tests/m5/scenarios/node, which its services know: the
// second copy of the key is the newer, the second of the trust list is damaged,
// and there are no network settings.
static struct image_file *file_named(struct image_file *files, size_t count, const char *path);

static void set_node_files(struct image_file *files, size_t count)
{
    enum { COPY = 128 };
    static const struct {
        const char *path, *body;
        uint64_t seq;
        bool damaged;
    } copies[] = {
        {"vectra/node/key.0", "the older of the two key copies!", 1, false},
        {"vectra/node/key.1", "the newer of the two key copies!", 2, false},
        {"vectra/node/trust.0", "key=00 role=admin name=host\n", 1, false},
        {"vectra/node/trust.1", "key=ff role=admin name=torn\n", 2, true},
    };
    static uint8_t bytes[sizeof copies / sizeof *copies][COPY];
    for (size_t i = 0; i < sizeof copies / sizeof *copies; i++) {
        size_t n = slot_envelope_encode(copies[i].seq, copies[i].body, strlen(copies[i].body),
                                        bytes[i], COPY);
        if (!n)
            die("a node file does not fit");
        if (copies[i].damaged)
            bytes[i][n - 1] ^= 1;
        struct image_file *f = file_named(files, count, copies[i].path);
        f->data = bytes[i];
        f->size = COPY;
    }
}

static uint8_t *image_made; // the last image, as it was before its boot

// A second NVMe disk that is nothing of ours: another system's partition. No
// run may change a byte of it (M07-1 §7).
enum { FOREIGN_SECTORS = 16384 };
static uint8_t foreign[(size_t)FOREIGN_SECTORS * SLOT_SECTOR];

static void foreign_disk(const char *path)
{
    static const uint8_t linux_type[16] = {0xaf, 0x3d, 0xc6, 0x0f, 0x83, 0x84, 0x72, 0x47,
                                           0x8e, 0x79, 0x3d, 0x69, 0xd8, 0x47, 0x7d, 0xe4};
    static uint8_t entries[128 * 128];
    memset(foreign, 0, sizeof foreign);
    foreign[446 + 4] = 0xee;
    foreign[510] = 0x55;
    foreign[511] = 0xaa;
    memcpy(entries, linux_type, 16);
    memcpy(entries + 16, "another's partit", 16);
    const uint64_t first = 2048, last = FOREIGN_SECTORS - 2048;
    memcpy(entries + 32, &first, 8);
    memcpy(entries + 40, &last, 8);
    for (int copy = 0; copy < 2; copy++) {
        uint64_t self = copy ? FOREIGN_SECTORS - 1 : 1, other = copy ? 1 : FOREIGN_SECTORS - 1;
        uint64_t table = copy ? FOREIGN_SECTORS - 33 : 2, low = 34, high = FOREIGN_SECTORS - 34;
        uint8_t *h = foreign + self * SLOT_SECTOR;
        const uint32_t head[3] = {0x10000, 92, 0}, count[2] = {128, 128};
        const uint32_t sum = slot_crc32(entries, sizeof entries);
        memcpy(h, "EFI PART", 8);
        memcpy(h + 8, head, sizeof head);
        memcpy(h + 24, &self, 8);
        memcpy(h + 32, &other, 8);
        memcpy(h + 40, &low, 8);
        memcpy(h + 48, &high, 8);
        memcpy(h + 56, "VectraOS disk 02", 16);
        memcpy(h + 72, &table, 8);
        memcpy(h + 80, count, sizeof count);
        memcpy(h + 88, &sum, 4);
        const uint32_t crc = slot_crc32(h, 92);
        memcpy(h + 16, &crc, 4);
        memcpy(foreign + table * SLOT_SECTOR, entries, sizeof entries);
    }
    write_file(path, foreign, sizeof foreign);
}

// The partition table and what is not the ESP or a record copy: as it was,
// whatever the run did. The other disk: every byte.
static const char *wrote_outside(struct config *c, const char *arch, bool unchanged)
{
    size_t size;
    const uint8_t *now = load(fmt("%s/%s-other.img", run_dir(c), arch), &size);
    if (size != sizeof foreign || memcmp(now, foreign, size))
        return "the other disk was written";
    now = load(fmt("%s/%s-esp.img", run_dir(c), arch), &size);
    uint64_t esp[2], record[2];
    const uint8_t *entry = image_made + 2 * (size_t)SLOT_SECTOR;
    memcpy(&esp[0], entry + 32, 8);
    memcpy(&esp[1], entry + 40, 8);
    memcpy(&record[0], entry + 128 + 32, 8);
    memcpy(&record[1], entry + 128 + 40, 8);
    if (size != IMAGE_SIZE)
        return "the boot disk changed its size";
    for (uint64_t block = 0; block < IMAGE_SIZE / SLOT_SECTOR; block++) {
        size_t at = block * SLOT_SECTOR;
        // On amd64 the firmware keeps its variables in a file of the ESP.
        bool may = (block >= esp[0] && block <= esp[1]) || block == record[0] ||
                   block == record[0] + SLOT_PART_BYTES / 2 / SLOT_SECTOR;
        if (may && (!unchanged || strcmp(arch, "arm64")))
            continue;
        if (memcmp(now + at, image_made + at, SLOT_SECTOR))
            return fmt("sector %llu, outside the ESP and the record, was written",
                       (unsigned long long)block);
    }
    return nullptr;
}

// A slot's files, in the order image_esp takes them.
static void set_slot(struct image_bytes out[IMAGE_SLOT_FILES], const struct slot_data *slot)
{
    for (size_t i = 0; i < SLOT_FILES; i++)
        out[i] = (struct image_bytes){slot->data[i], slot->size[i]};
    out[SLOT_FILES] = (struct image_bytes){slot->manifest, slot->manifest_size};
}

// Fills the room a file of fixed size has past its contents.
static void add_junk(struct image_file *f)
{
    uint8_t *data = xalloc(f->capacity);
    memset(data, 0xa5, f->capacity);
    memcpy(data, f->data, f->size);
    f->data = data;
    f->size = f->capacity;
}

// The same update but for gate, which its boot image then lacks.
void without_gate(const char *dir, const char *other)
{
    for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++) {
        size_t size = 0;
        const char *data = read_file(fmt("%s/%s", dir, remote_slot_files[i]), &size);
        if (!data)
            die("cannot read the update");
        const char *path = fmt("%s/%s", other, remote_slot_files[i]);
        make_dirs(path);
        if (strcmp(remote_slot_files[i], "bootfs.img") != 0) {
            write_file(path, data, size);
            continue;
        }
        static struct bootimg_file files[256];
        size_t n = 0;
        struct bootimg_entry e;
        for (uint32_t k = 0; bootimg_entry(data, size, k, &e) && n < 256; k++) {
            char *name = fmt("%.*s", (int)e.name_length, e.name);
            // Its manifest too: with that left in, the launcher refuses the
            // image at once, and no deadline is needed.
            if (strcmp(name, "bin/gate") != 0 && strcmp(name, "manifests/gate") != 0)
                files[n++] = (struct bootimg_file){name, e.data, e.size};
        }
        size_t length = bootimg_write(nullptr, 0, files, n);
        uint8_t *image = xalloc(length);
        bootimg_write(image, length, files, n);
        write_file(path, image, length);
        free(image);
    }
}

static struct image_file *file_named(struct image_file *files, size_t count, const char *path)
{
    for (size_t i = 0; i < count; i++) {
        if (!strcmp(files[i].path, path))
            return &files[i];
    }
    die("no %s in the image", path);
}

void node_disk(struct config *c, const char *arch, const struct node_contents *node,
               const char *image_path_out, const char *esp_dir)
{
    enum { COPY = 4096, INSTALLED_COPY = 65536 };
    const size_t copy_size = node->installed ? INSTALLED_COPY : COPY;
    const struct scenario sc = {.system = node->stray  ? "node-stray"
                                          : node->dry  ? "node-dry"
                                          : node->cuts ? "node-cuts"
                                                       : "none",
                                .node = true,
                                .cmdline = {"trace=1\n"}};
    struct image_esp esp = {.arm64 = !strcmp(arch, "arm64"), .installed = node->installed};
    esp.loader.data = load(image_path(c, arch, "efi", module_named(c, "loader")), &esp.loader.size);
    static struct slot_data slot;
    fill_slot(c, arch, &sc, 0, &slot);
    const char *lacking = remote_set_missing(slot.data[2], slot.size[2]);
    if (lacking)
        die("%s", lacking);
    for (int s = 0; s < 2; s++)
        set_slot(esp.slot[s], &slot);
    static struct image_file files[IMAGE_ESP_FILES];
    size_t count = image_esp(&esp, files);

    static uint8_t copy[3][INSTALLED_COPY];
    const struct {
        const char *path;
        const void *body;
        size_t length;
    } put[] = {{"vectra/node/key.0", node->key, sizeof node->key},
               {"vectra/node/trust.0", node->trust, strlen(node->trust)},
               {"vectra/node/net.0", node->net, node->net ? strlen(node->net) : 0}};
    for (unsigned i = 0; i < 3; i++) {
        if (!put[i].body)
            continue;
        if (!slot_envelope_encode(1, put[i].body, put[i].length, copy[i], copy_size))
            die("%s does not fit", put[i].path);
        struct image_file *f = file_named(files, count, put[i].path);
        f->data = copy[i];
        f->size = copy_size;
    }

    static uint8_t record[2][SLOT_SECTOR];
    for (int i = 0; i < 2; i++) {
        struct slot_record r = ON_A;
        r.seq = (uint64_t)i + 1;
        slot_record_encode(&r, record[i]);
    }
    uint8_t *image = nullptr;
    make_dirs(image_path_out);
    if (node->installed) {
        // The record partition: its two copies, half of it apart.
        static uint8_t partition[SLOT_PART_BYTES];
        memcpy(partition, record[0], SLOT_SECTOR);
        memcpy(partition + SLOT_PART_BYTES / 2, record[1], SLOT_SECTOR);
        write_file(image_path_out, partition, sizeof partition);
        for (size_t i = 0; i < count; i++) {
            if (files[i].capacity && files[i].size > files[i].capacity)
                die("%s is over its capacity", files[i].path);
        }
    } else {
        image = xalloc(IMAGE_SIZE);
        const char *error =
            image_write(image, files, count, (const uint8_t *[]){record[0], record[1]});
        if (error)
            die("the image cannot be written: %s", error);
        write_file(image_path_out, image, IMAGE_SIZE);
    }
    // What `vx warmboot` and `vx update from=` take, each exactly as long as it
    // is; and beside them the updates that must fall back: one whose kernel
    // panics, one that sends no heartbeat, one without gate.
    const char *good = fmt("%s.warm", image_path_out);
    for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++) {
        const char *path = fmt("%s/%s", good, remote_slot_files[i]);
        make_dirs(path);
        write_file(path, slot.data[i], slot.size[i]);
    }
    static const struct {
        const char *name, *cmdline;
    } bad[] = {{"panic", "trace=1 test.panic=early\n"}, {"mute", "trace=1 test.mute\n"}};
    for (unsigned b = 0; b < 2; b++) {
        for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++) {
            const char *path = fmt("%s.%s/%s", image_path_out, bad[b].name, remote_slot_files[i]);
            make_dirs(path);
            if (!strcmp(remote_slot_files[i], "cmdline"))
                write_file(path, bad[b].cmdline, strlen(bad[b].cmdline));
            else
                write_file(path, slot.data[i], slot.size[i]);
        }
    }
    without_gate(good, fmt("%s.nogate", image_path_out));
    // The same files as a tree, for an ESP that is there already.
    for (size_t i = 0; esp_dir && i < count; i++) {
        size_t size = files[i].capacity > files[i].size ? files[i].capacity : files[i].size;
        uint8_t *whole = xalloc(size ? size : 1);
        memset(whole, 0, size);
        if (files[i].size)
            memcpy(whole, files[i].data, files[i].size);
        const char *path = fmt("%s/%s", esp_dir, files[i].path);
        make_dirs(path);
        write_file(path, whole, size);
        free(whole);
    }
    free(image);
}

// The loader, the record and both slots (platform §3): the same system, but
// for what a scenario does to them.
static const char *make_image(struct config *c, const char *arch, const struct scenario *sc)
{
    struct image_esp esp = {.arm64 = !strcmp(arch, "arm64"), .exact = sc && sc->exact};
    esp.loader.data = load(image_path(c, arch, "efi", module_named(c, "loader")), &esp.loader.size);

    static uint8_t record[2][SLOT_SECTOR];
    for (int i = 0; i < 2; i++) {
        struct slot_record r = ON_A;
        r.seq = (uint64_t)i + 1;
        if (sc && sc->record[i].seq)
            r = sc->record[i];
        else if (sc)
            r = sc->record[0], r.seq--;
        slot_record_encode(&r, record[i]);
        if (i && sc && sc->torn)
            record[i][SLOT_RECORD_SIZE - 1] ^= 1; // its checksum
    }
    static struct slot_data slot[2];
    for (int s = 0; s < 2; s++) {
        fill_slot(c, arch, sc, s, &slot[s]);
        set_slot(esp.slot[s], &slot[s]);
    }
    static struct image_file files[IMAGE_ESP_FILES];
    size_t count = image_esp(&esp, files);
    for (size_t i = 0; sc && sc->junk && i < count; i++) {
        if (!strncmp(files[i].path, "vectra/a/", 9))
            add_junk(&files[i]);
    }
    if (sc && sc->damage[0] == MANIFEST_CUT) {
        struct image_file *f = file_named(files, count, "vectra/a/manifest");
        f->size /= 2;
        f->capacity = 0;
    }
    if (sc && sc->damage[0] == SHORT_KERNEL) {
        struct image_file *f = file_named(files, count, "vectra/a/kernel.elf");
        f->size--;
        f->capacity = 0;
    }

    if (sc && sc->node_files)
        set_node_files(files, count);
    if (sc && sc->gate)
        gate_files(c, arch, sc->import, files, count);
    if (sc && sc->settings) {
        enum { COPY = 256 };
        static uint8_t copy[COPY];
        if (!slot_envelope_encode(1, sc->settings, strlen(sc->settings), copy, COPY))
            die("the settings do not fit");
        struct image_file *f = file_named(files, count, "vectra/node/net.0");
        f->data = copy;
        f->size = COPY;
    }

    uint8_t *image = xalloc(IMAGE_SIZE);
    const char *error = image_write(image, files, count, (const uint8_t *[]){record[0], record[1]});
    if (error)
        die("image: %s", error);
    if (sc && sc->backup_differs) {
        uint8_t *h = image + IMAGE_SIZE - SLOT_SECTOR,
                *entries = image + IMAGE_SIZE - 33 * (size_t)SLOT_SECTOR;
        entries[56] ^= 1; // a letter of the first partition's name
        uint32_t sum = slot_crc32(entries, 128 * 128);
        memcpy(h + 88, &sum, 4);
        memset(h + 16, 0, 4);
        sum = slot_crc32(h, 92);
        memcpy(h + 16, &sum, 4);
    }
    const char *path = fmt("%s/%s-esp.img", run_dir(c), arch);
    write_file(path, image, IMAGE_SIZE);
    free(image_made);
    image_made = image;
    return path;
}

// The verdict (platform §4.6): every check line passes, the end marker is there
// and nothing panicked. A skip fails a run that expected the check to run.
static const char *judge(const char *log)
{
    if (strstr(log, "panic:"))
        return "it panicked";
    const char *end = strstr(log, "vx-check: end");
    if (!end)
        return "no end marker";
    if (!strstr(log, fmt("userboot: up on %d cores", CORES)))
        return "not every core came up";
    int passes = 0;
    for (const char *at = strstr(log, "vx-check: "); at && at < end;
         at = strstr(at + 1, "vx-check: ")) {
        if (at != log && at[-1] != '\n')
            continue; // repeated from a panic record
        const char *name = at + strlen("vx-check: ");
        const char *word = name + strcspn(name, " \r\n");
        if (strncmp(word, " pass", 5) != 0)
            return "a check did not pass";
        passes++;
    }
    return passes ? nullptr : "no checks ran";
}

// A loopback port nothing listens on now. Runs side by side must not share one,
// and one just chosen is not yet taken: each worker chooses in a range of its
// own, below those the host hands out. No range: any free port.
enum { PORTS_FIRST = 20000, PORTS_EACH = 100 };
static uint16_t port_base, port_next;

static uint16_t free_port(void)
{
    for (unsigned tries = 0; tries < PORTS_EACH; tries++) {
        uint16_t port = port_base ? port_base + port_next++ % PORTS_EACH : 0;
        int s = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {.sin_family = AF_INET,
                                .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
                                .sin_port = htons(port)};
        socklen_t size = sizeof a;
        bool got = s >= 0 && !bind(s, (struct sockaddr *)&a, sizeof a) &&
                   !getsockname(s, (struct sockaddr *)&a, &size);
        if (s >= 0)
            close(s);
        if (got)
            return ntohs(a.sin_port);
    }
    die("no port to forward");
}

enum { EXCHANGE = 262144 };

// The host's end of the network scenario: sends to the guest's listener through
// the forwarded port, ends, and has all of it back. Null, or what went wrong.
static const char *exchange(uint16_t port)
{
    static uint8_t out[EXCHANGE], in[EXCHANGE + 1];
    for (size_t i = 0; i < EXCHANGE; i++)
        out[i] = (uint8_t)(i * 31 + (i >> 8) + (i >> 16));
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(port)};
    if (s < 0 || connect(s, (struct sockaddr *)&a, sizeof a) || fcntl(s, F_SETFL, O_NONBLOCK))
        return "the host could not connect";
    signal(SIGPIPE, SIG_IGN); // a guest that closes early is a failure, not our end
    size_t sent = 0, received = 0;
    const char *why = nullptr;
    // No time of its own: this is a process the run ends with the machine.
    for (;;) {
        struct pollfd p = {.fd = s, .events = (short)(POLLIN | (sent < EXCHANGE ? POLLOUT : 0))};
        if (poll(&p, 1, -1) < 0) {
            why = "the host could not wait for the guest";
            break;
        }
        if (p.revents & POLLOUT) {
            ssize_t n = write(s, out + sent, EXCHANGE - sent);
            if (n > 0 && (sent += (size_t)n) == EXCHANGE)
                shutdown(s, SHUT_WR);
        }
        if (p.revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(s, in + received, sizeof in - received);
            if (n == 0 || (n < 0 && errno != EAGAIN))
                break;
            received += n > 0 ? (size_t)n : 0;
        }
    }
    close(s);
    if (!why && (received != EXCHANGE || memcmp(in, out, EXCHANGE)))
        why = "what the host got back is not what it sent";
    return why;
}

// What the last network run's host end found: null for all well.
static const char *peer_failure;

// Whether a check the log holds did not pass.
static bool check_failed(const char *log)
{
    for (const char *at = strstr(log, "\nvx-check: "); at; at = strstr(at + 1, "\nvx-check: ")) {
        const char *end = strchr(at + 1, '\n');
        const char *fail = strstr(at + 1, " fail");
        if (end && fail && fail < end)
            return true;
    }
    return false;
}

static double seconds_since(const struct timespec *start)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)(now.tv_sec - start->tv_sec) + (double)(now.tv_nsec - start->tv_nsec) / 1e9;
}

static bool all_seen(const struct scenario *sc, const char *log)
{
    for (size_t i = 0; i < sizeof sc->expect / sizeof *sc->expect && sc->expect[i]; i++)
        if (!strstr(log, sc->expect[i]))
            return false;
    return true;
}

// Runs the image under QEMU until it ends. The serial log, and why the run
// stopped if QEMU did not end it.
static const char *run(struct config *c, const char *arch, const struct scenario *sc,
                       const char **why_out, size_t *size)
{
    static const char *const qemu_arm[] = {"/opt/homebrew/bin/qemu-system-aarch64",
                                           "/usr/local/bin/qemu-system-aarch64",
                                           "/usr/bin/qemu-system-aarch64", nullptr};
    static const char *const qemu_amd[] = {"/opt/homebrew/bin/qemu-system-x86_64",
                                           "/usr/local/bin/qemu-system-x86_64",
                                           "/usr/bin/qemu-system-x86_64", nullptr};
    static const char *const edk2_arm[] = {"/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/local/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/share/AAVMF/AAVMF_CODE.fd", nullptr};
    static const char *const edk2_amd[] = {"/opt/homebrew/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/local/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/share/OVMF/OVMF_CODE_4M.fd",
                                           "/usr/share/OVMF/OVMF_CODE.fd",
                                           nullptr};

    bool arm = !strcmp(arch, "arm64");
    const char *qemu =
        find_first(arm ? "VX_QEMU_ARM64" : "VX_QEMU_AMD64", arm ? qemu_arm : qemu_amd);
    const char *firmware =
        find_first(arm ? "VX_EDK2_ARM64" : "VX_EDK2_AMD64", arm ? edk2_arm : edk2_amd);

    if (sc && sc->network)
        peer = netpeer_start();
    int listener = -1, served = 0;
    import_port = 0;
    if (sc && sc->import)
        listener = import_listen(&import_port);
    const char *image = make_image(c, arch, sc);
    if (listener >= 0)
        served = import_serve(c, arch, listener);

    // What an update scenario pushes: this system without the first one's mark.
    const char *update_dir = fmt("%s/update-%s", run_dir(c), arch);
    char *update_stamp = nullptr;
    if (sc && (sc->update || sc->fault)) {
        struct remote_file file[REMOTE_SLOT_FILES];
        update_stamp = update_files(c, arch, sc->system, file);
        for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++) {
            const char *path = fmt("%s/%s", update_dir, file[i].name);
            make_dirs(path);
            write_file(path, file[i].data, file[i].size);
        }
    }

    struct list a = {};
    const char *const common[] = {"-display", "none", "-serial", "stdio", "-monitor", "none",
                                  "-net",     "none", "-m",      "512",   "-drive"};
    push(&a, qemu);
    // A reset ends the run, except where the next boot is what is looked at.
    if (!(sc && (sc->update || sc->fault)) &&
        (!sc || sc->resets || !(sc->panics || sc->damage[0] == STAGE_HANGS)))
        push(&a, "-no-reboot");
    for (size_t i = 0; i < sizeof common / sizeof *common; i++)
        push(&a, common[i]);
    push(&a, fmt("if=pflash,format=raw,readonly=on,file=%s", firmware));
    push(&a, "-drive");
    push(&a, fmt("file=%s,format=raw,if=none,id=d", image));
    if (!(sc && sc->no_rng)) {
        push(&a, "-device");
        push(&a, "virtio-rng-pci");
    }
    // A disk for the system's own driver, behind a root port: it has a
    // function-level reset there, and its DMA goes through the unit.
    const char *scratch = fmt("%s/%s-scratch.img", run_dir(c), arch);
    static char disk[1 << 20];
    memcpy(disk, "VECTRA-DISK", 11);
    write_file(scratch, disk, sizeof disk);
    push(&a, "-device");
    push(&a, "pcie-root-port,id=rp0,chassis=1");
    push(&a, "-drive");
    push(&a, fmt("file=%s,format=raw,if=none,id=scratch", scratch));
    push(&a, "-device");
    push(&a, "virtio-blk-pci,drive=scratch,bus=rp0,disable-legacy=on,iommu_platform=on");
    // A network card for the system's own driver, on QEMU's user network.
    push(&a, "-device");
    push(&a, "pcie-root-port,id=rp1,chassis=2");
    push(&a, "-netdev");
    uint16_t forwarded = sc && sc->network ? free_port() : 0;
    uint16_t gated = sc && sc->gate ? free_port() : 0;
    // With a host of our own on the wire, the card's network is a hub of it and
    // the user network. That one is then kept to IPv4: it answers for whatever it
    // cannot route, the link's unicast frames that the hub copies to it too.
    static struct v6peer six;
    if (sc && sc->six)
        six = v6peer_start(17019);
    push(&a, forwarded ? fmt("user,id=net0,guestfwd=tcp:10.0.2.100:7-cmd:/bin/cat,"
                             "hostfwd=tcp:127.0.0.1:%u-:7",
                             forwarded)
             : gated   ? fmt("user,id=%s,hostfwd=tcp:127.0.0.1:%u-:17019",
                             six.pid ? "user0,ipv6=off" : "net0", gated)
                       : "user,id=net0");
    if (six.pid) {
        push(&a, "-netdev");
        push(&a, fmt("dgram,id=wire0,local.type=inet,local.host=127.0.0.1,local.port=%u,"
                     "remote.type=inet,remote.host=127.0.0.1,remote.port=%u",
                     six.qemu, six.ours));
        push(&a, "-netdev");
        push(&a, "hubport,id=hub0,hubid=0,netdev=user0");
        push(&a, "-netdev");
        push(&a, "hubport,id=hub1,hubid=0,netdev=wire0");
        push(&a, "-netdev");
        push(&a, "hubport,id=net0,hubid=0");
    }
    push(&a, "-device");
    push(&a, fmt("virtio-net-pci,netdev=net0,%sdisable-legacy=on,iommu_platform=on",
                 sc && sc->fixed_nic ? "" : "bus=rp1,"));
    uint16_t monitor = sc && sc->fault ? free_port() : 0;
    if (monitor) {
        push(&a, "-chardev");
        push(&a, fmt("socket,id=mon,host=127.0.0.1,port=%u,server=on,wait=off", monitor));
        push(&a, "-mon");
        push(&a, "chardev=mon");
    }
    // The boot disk, which firmware boots from and the system's driver then has
    // for the ESP service: confined like the others. Last, so that it is the
    // third disk function devmgr meets.
    push(&a, "-device");
    push(&a, "pcie-root-port,id=rp2,chassis=3");
    push(&a, "-device");
    push(&a, "nvme,drive=d,serial=VXBOOT,bus=rp2,bootindex=0");
    // And one that is another system's.
    const char *other = fmt("%s/%s-other.img", run_dir(c), arch);
    foreign_disk(other);
    push(&a, "-drive");
    push(&a, fmt("file=%s,format=raw,if=none,id=other", other));
    push(&a, "-device");
    push(&a, "pcie-root-port,id=rp3,chassis=4");
    push(&a, "-device");
    push(&a, "nvme,drive=other,serial=VXOTHER,bus=rp3");
    if (sc && sc->masked_limit_ns) {
        push(&a, "-icount");
        push(&a, "shift=0,sleep=off");
        // The clock chip too, or its alarm is due in a time that never passes.
        push(&a, "-rtc");
        push(&a, "clock=vm");
    }
    push(&a, "-smp");
    push(&a, fmt("%d", CORES));
    push(&a, "-M");
    push(&a, sc && sc->machine ? sc->machine : arm ? "virt,gic-version=3,iommu=smmuv3" : "q35");
    push(&a, "-cpu");
    push(&a, sc && sc->cpu ? sc->cpu : arm ? "cortex-a76" : "IvyBridge");

    int fd[2];
    int quiet = open("/dev/null", O_WRONLY);
    if (pipe(fd) || quiet < 0)
        die("cannot make a pipe");
    int pid = spawn(a.v, fd[1], quiet);
    close(fd[1]);
    close(quiet);

    static char log[1 << 20];
    size_t n = 0;
    memset(log, 0, sizeof log);
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    const char *why = "QEMU exited";
    // The remote loop's host, a process of its own: the console is read while
    // it works, which is through two warm boots.
    int looping = -1;
    unsigned limit = sc && (sc->loop || sc->update || sc->fault) ? 600 : 180;
    if (sc && sc->update == 3)
        limit = 900; // six resets and a warm boot
    gate_until = (uint64_t)(start.tv_sec + limit - 10) * UINT64_C(1000000000);
    peer_failure =
        forwarded || (gated && !(sc && sc->import)) ? "the guest never listened" : nullptr;
    bool exchanged = false, released = false;
    int host = 0; // the process that updates the node, or makes a fault
    int cut[2] = {-1, -1};
    size_t cut_seen = 0;
    // LINK_DROPS's host is told of these, each time the log has one more.
    struct {
        const char *line;
        char letter;
        size_t seen;
    } tell_of[] = {{"the last: no request in time", 't', 0},
                   {"launcher: this boot is confirmed", 'c', 0}};
    if (monitor && pipe(cut))
        die("cannot make a pipe");
    // The console again, each line with when it came: where a run's time goes.
    const char *times_path = fmt("%s/%s-times.log", run_dir(c), arch);
    make_dirs(times_path);
    FILE *times = fopen(times_path, "w");
    size_t timed = 0;
    for (;;) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (now.tv_sec - start.tv_sec >= limit) {
            why = fmt("timeout after %u s", limit);
            break;
        }
        // The remote loop's host and an update's are each a process of their
        // own: the serial line is read on, across the reboots.
        int ended = 0;
        if (looping > 0 && waitpid(looping, &ended, WNOHANG) == looping) {
            looping = 0;
            peer_failure =
                WIFEXITED(ended) && !WEXITSTATUS(ended) ? nullptr : "the host's side failed";
            if (peer_failure) {
                why = peer_failure;
                break;
            }
        }
        if (host) {
            int status;
            if (waitpid(host, &status, WNOHANG) == host) {
                peer_failure =
                    WIFEXITED(status) && !WEXITSTATUS(status) ? nullptr : "the host's side failed";
                host = 0;
                break;
            }
        }
        struct pollfd p = {.fd = fd[0], .events = POLLIN};
        if (poll(&p, 1, host ? 100 : 1000) <= 0)
            continue;
        ssize_t got = read(fd[0], log + n, sizeof log - n - 1);
        if (got <= 0)
            break;
        for (ssize_t i = 0; i < got; i++) {
            // Firmware output carries terminal escapes and NULs.
            if (!log[n + (size_t)i])
                log[n + (size_t)i] = ' ';
        }
        n += (size_t)got;
        log[n] = '\0';
        for (const char *end; times && (end = strchr(log + timed, '\n'));
             timed = (size_t)(end - log) + 1)
            fprintf(times, "%7.1f %.*s\n", seconds_since(&start), (int)(end - (log + timed)),
                    log + timed);
        if (sc && sc->until_seen && check_failed(log)) {
            why = "a check did not pass";
            break;
        }
        if (sc && sc->until_seen && all_seen(sc, log)) {
            why = "seen";
            break;
        }
        for (size_t i = 0; monitor && sc->fault == LINK_DROPS && i < 2; i++) {
            const char *at = strstr(log + tell_of[i].seen, tell_of[i].line);
            if (!at)
                continue;
            tell_of[i].seen = (size_t)(at - log) + 1;
            if (write(cut[1], &tell_of[i].letter, 1) != 1)
                why = "the host could not be told";
        }
        // The update says it has done a step: the power is cut there.
        const char *here = monitor ? strstr(log + cut_seen, "esp: test: cut here") : nullptr;
        if (here && strchr(here, '\n')) {
            cut_seen = (size_t)(here - log) + 1;
            if (!monitor_command(monitor, "system_reset") || write(cut[1], "r", 1) != 1) {
                why = "the power could not be cut";
                break;
            }
        }
        if (sc && sc->fault && !exchanged && strstr(log, "net: address ") &&
            strstr(log, "gate: listening")) {
            exchanged = true;
            fflush(stdout);
            host = fork();
            if (host < 0)
                die("cannot fork");
            if (!host) {
                close(fd[0]);
                const char *failure = fault_peer(c, arch, sc->fault, gated, monitor, update_dir,
                                                 update_stamp, cut[0]);
                if (failure)
                    fprintf(stderr, "vx: fault: %s\n", failure);
                fflush(stdout);
                fflush(stderr);
                _exit(failure ? 1 : 0);
            }
        }
        // A process of its own too: the console is read while it exchanges.
        if (forwarded && looping < 0 && strstr(log, "netcheck: listening")) {
            fflush(stdout);
            fflush(stderr);
            looping = fork();
            if (looping < 0)
                die("cannot fork");
            if (!looping) {
                close(fd[0]);
                const char *failure = exchange(forwarded);
                if (failure)
                    fprintf(stderr, "vx: exchange: %s\n", failure);
                _exit(failure ? 1 : 0);
            }
            peer_failure = "the host's side did not end";
        }
        if (sc && sc->import && !released && strstr(log, "importcheck: the peer was seen lost")) {
            released = true;
            import_release(c, arch);
        }
        if (sc && sc->update && !exchanged && strstr(log, "net: address ") &&
            strstr(log, "gate: listening")) {
            exchanged = true;
            fflush(stdout);
            host = fork();
            if (host < 0)
                die("cannot fork");
            if (!host) {
                const char *failure =
                    sc->update == 3
                        ? trial_peer(c, arch, gated, update_dir, update_stamp)
                        : update_peer(c, arch, gated, sc->update == 2, update_dir, update_stamp);
                if (failure)
                    fprintf(stderr, "vx: update: %s\n", failure);
                fflush(stderr);
                _exit(failure ? 1 : 0);
            }
        }
        if (gated && sc->loop && looping < 0 && strstr(log, "net: address ") &&
            strstr(log, "loopcheck: the host may begin")) {
            fflush(stdout);
            fflush(stderr);
            looping = fork();
            if (looping < 0)
                die("cannot fork");
            if (!looping) {
                close(fd[0]);
                const char *failure = loop_peer(c, arch, gated);
                if (failure)
                    fprintf(stderr, "vx: loop: %s\n", failure);
                fflush(stdout);
                _exit(failure ? 1 : 0);
            }
            peer_failure = "the host's side did not end";
        }
        // A process of its own too, so that the console is read while it works.
        if (gated && !sc->update && !sc->loop && !sc->fault && !sc->import && looping < 0 &&
            strstr(log, "net: address ") && strstr(log, "gatecheck: the host may begin")) {
            fflush(stdout);
            fflush(stderr);
            looping = fork();
            if (looping < 0)
                die("cannot fork");
            if (!looping) {
                close(fd[0]);
                const char *failure = six.pid ? gate_peer6(c, arch, six.port) : nullptr;
                if (!failure && six.pid)
                    printf("vx: %s: gate answered over IPv6\n", arch);
                if (!failure)
                    failure = gate_peer(c, arch, gated);
                if (failure)
                    fprintf(stderr, "vx: gate: %s\n", failure);
                fflush(stdout);
                _exit(failure ? 1 : 0);
            }
            peer_failure = "the host's side did not end";
        }
        const char *panic = strstr(log, "panic:");
        if (!(sc && sc->panics) && panic && strchr(panic, '\n')) {
            why = "it panicked";
            break;
        }
        if (n == sizeof log - 1) {
            why = "too much output";
            break;
        }
    }
    if (times)
        fclose(times);
    if (host) { // QEMU ended first
        kill(host, SIGKILL);
        waitpid(host, nullptr, 0);
    }
    kill_child(pid);
    if (served) {
        // Our own server, started above.
        kill(served, SIGKILL);
        waitpid(served, nullptr, 0);
    }
    close(fd[0]);
    if (monitor) {
        close(cut[0]);
        close(cut[1]);
    }
    if (looping > 0) {
        // QEMU has gone: the host's side has nothing left to talk to. It is
        // given what is left of the run's own limit to say so.
        int ended = 0;
        pid_t done;
        while (!(done = waitpid(looping, &ended, WNOHANG)) &&
               !clock_gettime(CLOCK_MONOTONIC, &now) && now.tv_sec - start.tv_sec < limit)
            usleep(100000);
        if (!done) {
            kill(looping, SIGKILL);
            waitpid(looping, &ended, 0);
        }
        if (WIFEXITED(ended) && !WEXITSTATUS(ended))
            peer_failure = nullptr;
    }
    netpeer_stop(&peer);
    v6peer_stop(&six);
    write_file(fmt("%s/%s-serial.log", run_dir(c), arch), log, n);
    *why_out = why;
    *size = n;
    return log;
}

static void print_tail(const char *log, size_t n)
{
    size_t from = n;
    for (int lines = 0; from && lines <= 40; from--)
        lines += log[from - 1] == '\n';
    fprintf(stderr, "%s\n", log + from);
}

// The budget table is platform.md §5, and there is no other copy. A row with no
// measurement is said to have none (F-platform-22). Nothing is judged here:
// times count on hardware only (F-platform-23).
static void report_budgets(const char *arch, const char *log)
{
    size_t size;
    const char *table = read_file("docs/design/platform.md", &size);
    const char *from = table ? strstr(table, "\n## 5. Budgets\n") : nullptr;
    if (!from)
        die("the budget table is missing from docs/design/platform.md");
    const char *to = strstr(from + 4, "\n## ");
    unsigned rows = 0, measured = 0;
    for (const char *line = strchr(from + 4, '\n'); line && line < to;
         line = strchr(line + 1, '\n')) {
        if (strncmp(line, "\n| `", 4) != 0)
            continue;
        const char *end = strchr(line + 3, '|');
        // Every name in the row's first cell.
        for (const char *at = line + 3; end && at && at < end;) {
            const char *close = strchr(at + 1, '`');
            if (!close || close > end)
                break;
            const char *want = fmt("vx-bench: %.*s ", (int)(close - at - 1), at + 1);
            rows++;
            // Sizes come from the files, not the log.
            measured += strstr(log, want) || strncmp(at, "`size.kernel`", 13) == 0;
            at = strchr(close + 1, '`');
        }
    }
    printf("%s budgets: %u of %u rows in platform.md have a measurement so far\n", arch, measured,
           rows);
}

// The loadable bytes of the stripped kernel (platform §5, size.kernel).
static uint64_t kernel_size(struct config *c, const char *arch)
{
    size_t size;
    const uint8_t *e = load(image_path(c, arch, "kernel", module_named(c, "kernel")), &size);
    uint64_t end = 0, table = 0;
    uint16_t count = 0;
    memcpy(&table, e + 32, 8);
    memcpy(&count, e + 56, 2);
    for (uint16_t i = 0; i < count && table + (i + 1u) * 56u <= size; i++) {
        const uint8_t *p = e + table + i * 56u;
        uint32_t type;
        uint64_t offset, filled;
        memcpy(&type, p, 4);
        memcpy(&offset, p + 8, 8);
        memcpy(&filled, p + 32, 8);
        if (type == 1 && offset + filled > end)
            end = offset + filled;
    }
    return end;
}

// What the run did to its disk (platform §3.2): the older record copy holds the
// counted try. On arm64 no other sector differs; on amd64 the firmware keeps its
// variables in a file there.
static const char *wrote_one_sector(struct config *c, const char *arch)
{
    size_t size;
    const uint8_t *now = load(fmt("%s/%s-esp.img", run_dir(c), arch), &size);
    struct slot_gpt gpt;
    uint64_t copy[2];
    if (size != IMAGE_SIZE ||
        !slot_gpt_header(now + SLOT_SECTOR, SLOT_SECTOR, 1, IMAGE_SIZE / SLOT_SECTOR - 1, &gpt) ||
        slot_gpt_find(&gpt, now + gpt.table * SLOT_SECTOR, SLOT_SECTOR, 2048, copy) !=
            SLOT_GPT_FOUND)
        return "no record partition in the image";
    struct slot_record r;
    unsigned older;
    if (!slot_record_read(now + copy[0] * SLOT_SECTOR, SLOT_SECTOR, now + copy[1] * SLOT_SECTOR,
                          SLOT_SECTOR, &r, &older) ||
        r.seq != 3 || r.tries != 2 || older != 0)
        return "the try was not counted in the second copy";
    for (size_t at = 0; !strcmp(arch, "arm64") && at < IMAGE_SIZE; at += SLOT_SECTOR) {
        if (at != copy[1] * SLOT_SECTOR && memcmp(now + at, image_made + at, SLOT_SECTOR) != 0)
            return fmt("sector %llu was written too", (unsigned long long)(at / SLOT_SECTOR));
    }
    return nullptr;
}

static bool image_blocks(void *ctx, uint64_t block, uint32_t count, void *out)
{
    if (block >= IMAGE_SIZE / SLOT_SECTOR || count > IMAGE_SIZE / SLOT_SECTOR - block)
        return false;
    memcpy(out, (const uint8_t *)ctx + block * SLOT_SECTOR, (size_t)count * SLOT_SECTOR);
    return true;
}

// After an update only the slot written, the record and the node files differ
// from the image as made (M05-3 §7). On amd64 the firmware writes there too.
// The loader's three files, which update-loader turns round (M05-3 §3.5).
static const char *const loader_paths[2][3] = {
    {"EFI/vectra/BOOTX64.EFI", "EFI/vectra/LOADER.OLD", "EFI/vectra/LOADER.NEW"},
    {"EFI/vectra/BOOTAA64.EFI", "EFI/vectra/LOADER.OLD", "EFI/vectra/LOADER.NEW"},
};

static const char *wrote_within(struct config *c, const char *arch, bool loader)
{
    size_t size;
    const uint8_t *now = load(fmt("%s/%s-esp.img", run_dir(c), arch), &size);
    struct slot_gpt gpt;
    uint64_t copy[2];
    if (size != IMAGE_SIZE ||
        !slot_gpt_header(now + SLOT_SECTOR, SLOT_SECTOR, 1, IMAGE_SIZE / SLOT_SECTOR - 1, &gpt) ||
        slot_gpt_find(&gpt, now + gpt.table * SLOT_SECTOR, SLOT_SECTOR, 2048, copy) !=
            SLOT_GPT_FOUND)
        return "no record partition in the image";
    const char *const *three = loader_paths[!strcmp(arch, "arm64")];
    const char *const paths[] = {
        "vectra/b/boot.efi",
        "vectra/b/kernel.elf",
        "vectra/b/bootfs.img",
        "vectra/b/cmdline",
        "vectra/b/manifest",
        "vectra/node/trust.0",
        "vectra/node/trust.1",
        three[0],
        three[1],
        three[2],
    };
    enum { PATHS = sizeof paths / sizeof *paths, SLOT_PATHS = PATHS - 3 };
    static struct fat32_want want[PATHS];
    for (unsigned i = 0; i < PATHS; i++)
        want[i].path = paths[i];
    static struct fat32_scratch scratch;
    static struct fat32_map map;
    const uint8_t *entry = now + 2 * (size_t)SLOT_SECTOR;
    uint64_t first = 0, last = 0;
    memcpy(&first, entry + 32, 8);
    memcpy(&last, entry + 40, 8);
    const struct fat32_disk disk = {image_blocks, (void *)image_made, SLOT_SECTOR, first,
                                    last - first + 1};
    if (fat32_map_build(&disk, want, PATHS, &scratch, &map) != FAT32_OK)
        return "the image's files cannot be mapped";
    for (size_t at = 0; !strcmp(arch, "arm64") && at < IMAGE_SIZE; at += SLOT_SECTOR) {
        if (!memcmp(now + at, image_made + at, SLOT_SECTOR))
            continue;
        uint64_t block = at / SLOT_SECTOR;
        bool allowed = block == copy[0] || block == copy[1];
        for (unsigned f = 0; f < (loader ? PATHS : SLOT_PATHS) && !allowed; f++) {
            // A loader swap writes the block its directory entries are in.
            allowed = f >= SLOT_PATHS && block == map.file[f].dir_block;
            for (uint32_t x = 0; x < map.file[f].extents; x++)
                allowed |= block >= map.file[f].extent[x].block &&
                           block - map.file[f].extent[x].block < map.file[f].extent[x].count;
        }
        if (!allowed)
            return fmt("sector %llu was written", (unsigned long long)block);
    }
    return nullptr;
}

// The new loader is where the old was started from, and the old is kept.
static const char *loader_swapped(struct config *c, const char *arch)
{
    size_t size;
    const uint8_t *now = load(fmt("%s/%s-esp.img", run_dir(c), arch), &size);
    const char *const *three = loader_paths[!strcmp(arch, "arm64")];
    static struct fat32_want want[2];
    want[0].path = three[0];
    want[1].path = three[1];
    static struct fat32_scratch scratch;
    static struct fat32_map map;
    const uint8_t *entry = now + 2 * (size_t)SLOT_SECTOR;
    uint64_t first = 0, last = 0;
    memcpy(&first, entry + 32, 8);
    memcpy(&last, entry + 40, 8);
    const struct fat32_disk disk = {image_blocks, (void *)now, SLOT_SECTOR, first,
                                    last - first + 1};
    if (fat32_map_build(&disk, want, 2, &scratch, &map) != FAT32_OK)
        return "the loader's files cannot be mapped";
    struct remote_file loader;
    update_loader_file(c, arch, &loader);
    for (unsigned f = 0; f < 2; f++) {
        size_t length = loader.size + (f ? 0 : sizeof LOADER_MARK), at = 0;
        for (uint32_t x = 0; x < map.file[f].extents && at < length; x++) {
            const uint8_t *from = now + map.file[f].extent[x].block * SLOT_SECTOR;
            for (size_t i = 0; i < (size_t)map.file[f].extent[x].count * SLOT_SECTOR; i++, at++) {
                if (at >= length)
                    break;
                uint8_t expected =
                    at < loader.size ? loader.data[at] : (uint8_t)LOADER_MARK[at - loader.size];
                if (from[i] != expected)
                    return f ? "LOADER.OLD is not the old loader" : "the new loader is not there";
            }
        }
        if (at < length)
            return "a loader file is short";
    }
    return nullptr;
}

static int scenario_run(struct config *c, const char *arch, const struct scenario *sc)
{
    struct timespec began;
    clock_gettime(CLOCK_MONOTONIC, &began);
    // What the host's side pushes there owes no faults of its own.
    if (setenv("VX_IN_HARNESS", "1", 1))
        die("cannot set VX_IN_HARNESS");
    const char *why;
    size_t n;
    const char *log = run(c, arch, sc, &why, &n);
    // The last boot of the run is the one judged.
    const char *last = nullptr;
    for (const char *at = strstr(log, "vectra: slot "); at; at = strstr(at + 1, "vectra: slot "))
        last = at;
    const char *failure = last ? judge(last) : "no kernel came up";
    // An update ends with the host, not with the system.
    if ((sc->update || sc->fault) && last)
        failure = !sc->panics && strstr(log, "panic:") ? "it panicked" : peer_failure;
    // One that is to stop with an error fails its userboot.exit check.
    if (sc->fails && last && !strstr(log, "panic:") && strstr(last, "vx-check: end"))
        failure = nullptr;
    if (sc->resets && last && (sc->panics || !strstr(log, "panic:")) &&
        !strstr(last, "vx-check: end"))
        failure = nullptr;
    // Ended by the harness, once it had what it looks for.
    if (sc->until_seen && last && !strcmp(why, "seen") && !strstr(log, "panic:"))
        failure = nullptr;
    if (!failure && !sc->masked_limit_ns && !sc->system)
        failure = missing_test(c, arch, last);
    if (!failure && last[strlen("vectra: slot ")] != sc->slot)
        failure = "the wrong slot came up";
    if (!failure && sc->panics && !strstr(log, "panic:"))
        failure = "nothing panicked";
    if (!failure && sc->network)
        failure = peer_failure;
    // What the host saw goes before what the cut run then lacks.
    if (sc->gate && peer_failure)
        failure = peer_failure;
    // The third writes both slots in turn: it is judged by what the host saw.
    if (!failure && (sc->update == 1 || sc->update == 2))
        failure = wrote_within(c, arch, sc->update == 1);
    if (!failure && sc->update == 1)
        failure = loader_swapped(c, arch);
    if (!failure && sc->one_sector)
        failure = wrote_one_sector(c, arch);
    if (!failure)
        failure = wrote_outside(c, arch, sc->unchanged);
    if (!failure && sc->masked_limit_ns) {
        static const char name[] = "vx-bench: kernel.masked_max ";
        const char *at = strstr(log, name);
        unsigned long long took = at ? strtoull(at + sizeof name - 1, nullptr, 10) : 0;
        if (!at || took > sc->masked_limit_ns)
            failure = fmt("interrupts were masked for %llu ns", took);
        else
            printf("vx: %s %s: at most %llu ns masked\n", arch, sc->name, took);
    }
    unsigned adopted = 0;
    for (const char *at = strstr(log, " is adopted"); at; at = strstr(at + 1, " is adopted"))
        adopted++;
    if (!failure && adopted != sc->adopts)
        failure = fmt("a unit was adopted %u times, not %u", adopted, sc->adopts);
    if (!failure && sc->in_order[0]) {
        const char *first = strstr(log, sc->in_order[0]);
        if (!first || !strstr(first, sc->in_order[1]) || strstr(log, sc->in_order[1]) < first)
            failure = fmt("the log lacks \"%s\" and then \"%s\"", sc->in_order[0], sc->in_order[1]);
    }
    for (size_t i = 0; !failure && i < 16 && sc->expect[i]; i++) {
        if (!strstr(log, sc->expect[i]))
            failure = fmt("the log lacks \"%s\"", sc->expect[i]);
    }
    if (!failure) {
        printf("vx: %s %s: passed (%.1f s)\n", arch, sc->name, seconds_since(&began));
        return 0;
    }
    if (strcmp(why, "QEMU exited") != 0 && strcmp(why, "halted") != 0)
        failure = fmt("%s (%s)", failure, why);
    fprintf(stderr, "vx: %s %s: failed (%.1f s): %s\n", arch, sc->name, seconds_since(&began),
            failure);
    print_tail(log, n);
    write_file(fmt("%s/%s-failed.log", run_dir(c), arch), log, n);
    return 1;
}

const char *run_dir(const struct config *c)
{
    return c->run_dir ? c->run_dir : fmt("%s/%s", c->build_dir, c->variant);
}

// A scenario to run, and what became of it.
struct job {
    const char *arch;
    const struct scenario *sc;
    const char *dir;
    struct timespec began;
    double took;
    int pid, failed;
};

enum {
    JOBS_MAX = 2 *
    (sizeof scenarios / sizeof *scenarios + sizeof launcher_scenarios / sizeof *launcher_scenarios)
};

static struct job jobs[JOBS_MAX];
static size_t job_count;

static size_t left_out; // timed ones, for --exit

// VX_SCENARIO, where set, names what is run, the timed ones with it.
static void queue(const struct config *c, const char *arch, const struct scenario *sc)
{
    const char *only = getenv("VX_SCENARIO");
    if ((sc->arch && strcmp(sc->arch, arch)) || (only && !strstr(sc->name, only)))
        return;
    if (sc->timed && !c->exit && !only) {
        left_out++;
        return;
    }
    jobs[job_count++] = (struct job){.arch = arch, .sc = sc};
}

static int remove_one(const char *path, const struct stat *s, int type, struct FTW *walk)
{
    (void)s, (void)type, (void)walk;
    return remove(path);
}

// A run's directory: build/<variant>/run/<arch>-<its name>, empty at its start.
static const char *job_dir(const struct config *c, const struct job *j)
{
    char *name = fmt("%s", j->sc->name);
    for (char *p = name; *p; p++) {
        if (!strchr("abcdefghijklmnopqrstuvwxyz0123456789", *p))
            *p = '-';
    }
    const char *dir = fmt("%s/%s/run/%s-%s", c->build_dir, c->variant, j->arch, name);
    (void)nftw(dir, remove_one, 16, FTW_DEPTH | FTW_PHYS);
    make_dirs(fmt("%s/output", dir));
    return dir;
}

// The process of one run: its output goes to a file, printed when it ends.
static void work(struct config *c, struct job *j, unsigned slot)
{
    int out = open(fmt("%s/output", j->dir), O_WRONLY | O_CREAT | O_TRUNC, 0666);
    if (out < 0 || dup2(out, 1) < 0 || dup2(out, 2) < 0)
        die("%s: cannot write", j->dir);
    close(out);
    setvbuf(stdout, nullptr, _IOLBF, 0);
    port_base = (uint16_t)(PORTS_FIRST + slot * PORTS_EACH);
    c->run_dir = j->dir;
    int failed = scenario_run(c, j->arch, j->sc);
    // The disks are large, and a run that passed has no more use for them.
    if (!failed) {
        (void)remove(fmt("%s/%s-esp.img", j->dir, j->arch));
        (void)remove(fmt("%s/%s-scratch.img", j->dir, j->arch));
        (void)remove(fmt("%s/%s-other.img", j->dir, j->arch));
    }
    fflush(stdout);
    _exit(failed ? 1 : 0);
}

static int by_time(const void *a, const void *b)
{
    const struct job *x = a, *y = b;
    return (x->took < y->took) - (x->took > y->took);
}

// As many at once as VX_JOBS says; by default half the processors. A run mostly
// waits on the guest's timers, so more than a processor for each guest core.
static int run_jobs(struct config *c)
{
    long cores = sysconf(_SC_NPROCESSORS_ONLN);
    unsigned long at_once = cores < 2 ? 1 : (unsigned long)cores / 2;
    const char *asked = getenv("VX_JOBS");
    if (asked && *asked)
        at_once = strtoul(asked, nullptr, 10);
    enum { SLOTS = 64 };
    at_once = at_once < 1 ? 1 : at_once > SLOTS ? SLOTS : at_once;
    struct job *in[SLOTS] = {};
    struct timespec began;
    clock_gettime(CLOCK_MONOTONIC, &began);
    size_t next = 0, done = 0;
    int status = 0;
    while (done < job_count) {
        for (unsigned k = 0; k < at_once && next < job_count; k++) {
            if (in[k])
                continue;
            struct job *j = in[k] = &jobs[next++];
            j->dir = job_dir(c, j);
            clock_gettime(CLOCK_MONOTONIC, &j->began);
            j->pid = fork_worker();
            if (!j->pid)
                work(c, j, k);
        }
        int ended = 0, pid = wait_any(&ended);
        if (pid < 0)
            die("a run was lost");
        for (unsigned k = 0; k < at_once; k++) {
            struct job *j = in[k];
            if (!j || j->pid != pid)
                continue;
            j->took = seconds_since(&j->began);
            j->failed = !WIFEXITED(ended) || WEXITSTATUS(ended);
            size_t size = 0;
            const char *said = read_file(fmt("%s/output", j->dir), &size);
            if (said)
                fwrite(said, 1, size, stdout);
            if (j->failed) {
                status = 1;
                printf("vx: %s %s: its files are in %s\n", j->arch, j->sc->name, j->dir);
            }
            fflush(stdout);
            in[k] = nullptr;
            done++;
        }
    }
    if (job_count > 1) {
        qsort(jobs, job_count, sizeof *jobs, by_time);
        double sum = 0;
        for (size_t i = 0; i < job_count; i++)
            sum += jobs[i].took;
        printf("vx: %zu runs in %.1f s, %lu at once; their times sum to %.1f s; the longest:\n",
               job_count, seconds_since(&began), at_once, sum);
        for (size_t i = 0; i < job_count && i < 10; i++)
            printf("vx:   %7.1f s  %s %s\n", jobs[i].took, jobs[i].arch, jobs[i].sc->name);
    }
    return status;
}

int boot_faults(struct config *c, const char *arch)
{
    const struct {
        const struct scenario *v;
        size_t n;
    } lists[] = {{scenarios, sizeof scenarios / sizeof *scenarios},
                 {launcher_scenarios, sizeof launcher_scenarios / sizeof *launcher_scenarios}};
    c->exit = true; // all of them: the push puts the remote set at risk
    for (unsigned k = 0; k < 2; k++) {
        for (size_t i = 0; i < lists[k].n; i++) {
            if (lists[k].v[i].faults)
                queue(c, arch, &lists[k].v[i]);
        }
    }
    return run_jobs(c);
}

// The first boot of an architecture, alone: it prints what it timed. Then its
// launcher scenarios are queued.
static int first_boot(struct config *c, const char *arch)
{
    if (c->slots) {
        for (size_t i = 0; i < sizeof scenarios / sizeof *scenarios; i++)
            queue(c, arch, &scenarios[i]);
        return 0;
    }
    struct timespec began;
    clock_gettime(CLOCK_MONOTONIC, &began);
    const char *why;
    size_t n;
    const char *log = run(c, arch, nullptr, &why, &n);
    const char *failure = judge(log);
    if (!failure)
        failure = missing_test(c, arch, log);
    if (c->control) {
        // The harness is checked: this run has to fail.
        if (failure && strstr(log, "panic: the harness control")) {
            printf("vx: %s control run failed as it must (%s)\n", arch, failure);
            return 0;
        }
        fprintf(stderr, "vx: %s control run was not judged a failure for its panic\n", arch);
        return 1;
    }
    if (!failure) {
        for (const char *at = strstr(log, "vx-bench: "); at; at = strstr(at + 1, "vx-bench: "))
            printf("%s %.*s\n", arch, (int)strcspn(at, "\r\n"), at);
        printf("%s vx-bench: size.kernel %llu bytes\n", arch,
               (unsigned long long)kernel_size(c, arch));
        report_budgets(arch, log);
        printf("vx: %s boot passed (%.1f s)\n", arch, seconds_since(&began));
        for (size_t i = 0; i < sizeof launcher_scenarios / sizeof *launcher_scenarios; i++) {
            if (launcher_scenarios[i].debug_only && !strcmp(c->variant, "release"))
                continue;
            queue(c, arch, &launcher_scenarios[i]);
        }
        return 0;
    }
    // A run that ended some other way says why itself.
    if (strcmp(why, "QEMU exited") == 0)
        why = failure;
    fprintf(stderr, "vx: %s boot failed: %s\n", arch, why);
    print_tail(log, n);
    return 1;
}

int boot(struct config *c)
{
    int status = 0;
    if (c->arches & ARCH_ARM64)
        status |= first_boot(c, "arm64");
    if (c->arches & ARCH_AMD64)
        status |= first_boot(c, "amd64");
    status |= run_jobs(c);
    if (left_out)
        printf("vx: %zu runs that wait out a timeout were left to --exit\n", left_out);
    return status;
}
