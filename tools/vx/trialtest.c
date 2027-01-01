// SPDX-License-Identifier: BSD-2-Clause
// The ways a trial ends that `update` committed on reconnect and left to fall
// back do not show (platform §4.2, M05-3 §3.3): the modes `auto` and `manual`,
// `rollback` and `reboot other` over a session, the whole of `update` by the
// client kept with the base (R12), and a warm boot from a trial, after which
// `commit` commits no slot.
#include <signal.h>
#include <unistd.h>

#include "gatetest.h"
#include "remote.h"

#define RUN(want, ...)                                                                             \
    do {                                                                                           \
        const char *e =                                                                            \
            gate_command(c, arch, (const char *const[]){__VA_ARGS__, nullptr}, 0, want);           \
        if (e)                                                                                     \
            return e;                                                                              \
    } while (0)

#define STATUS(want)                                                                               \
    do {                                                                                           \
        if (!(status = gate_status(c, arch, want)))                                                \
            return "the node did not come to what was expected";                                   \
    } while (0)

#define HAS(want)                                                                                  \
    do {                                                                                           \
        if (!strstr(status, want)) {                                                               \
            fprintf(stderr, "vx: trial: status lacks \"%s\":\n%s\n", want, status);                \
            return "status did not say what was expected";                                         \
        }                                                                                          \
    } while (0)

const char *trial_peer(struct config *c, const char *arch, uint16_t port, const char *dir,
                       const char *stamp)
{
    signal(SIGPIPE, SIG_IGN);
    gate_node(c, arch, port);
    const char *from = fmt("from=%s", dir), *commit = fmt("stamp=%s", stamp), *status;
    const char *program = fmt("%s/%s/%s-user/pushed/pushed", c->build_dir, c->variant, arch);
    STATUS("slot=a");

    // The batch runner and its record (remote-loop §3.1): the first failure ends
    // the batch, and a host-OS boot is counted with its reason.
    const char *steps = fmt("%s/batch", dir), *record = fmt("%s/runs.tsv", dir),
               *to = fmt("record=%s", record);
    static const char text[] = "# a comment\nstatus\nrun nothing\nstatus\n";
    (void)unlink(record);
    write_file(steps, text, sizeof text - 1);
    const char *failed =
        gate_command(c, arch, (const char *const[]){"batch", "test", steps, to, nullptr}, 1,
                     "1 passed, 1 failed, 1 skipped");
    if (failed)
        return failed;
    RUN("host-OS boots for", "host-boot", "test", "the", "first", "deploy", to);
    RUN("in all: 1 host-OS boots", "record", to);

    // auto: the node commits by itself, once gate listens and the boot set is up.
    RUN("committed", "update", "test", "mode=auto", from);
    STATUS("slot=b");
    HAS("state=committed");
    HAS("mode=auto");

    // manual: on trial with no deadline until somebody says.
    RUN("mode=manual", "update", "test", "mode=manual", from);
    STATUS("slot=a");
    HAS("trial=1");
    HAS("confirmed=0");
    HAS("deadline=0");
    HAS("mode=manual");
    sleep(5);
    STATUS("state=trial");
    RUN("ok", "commit", "test", commit);
    STATUS("state=committed");

    // A committed update is undone: the spare, which is b, and reversibly.
    RUN("ok", "rollback", "test");
    STATUS("slot=b");
    HAS("state=committed");
    HAS("spare=1");

    // The next start goes once to another UEFI entry. QEMU has none of that
    // number, so the firmware comes back to us: that the machine did start again
    // shows in the pushed program being gone.
    RUN("leaving with 0", "run", "test", program, "exit", "0");
    RUN("ok", "reboot", "test", "other", "9999");
    for (;;) {
        static const char *const words[] = {"run", "test", "pushed", "exit", "0", nullptr};
        sleep(2);
        const char *status_now = gate_status(c, arch, "slot=b");
        if (!status_now)
            return "the node did not come back from `reboot other`";
        // Gone with the memory of the system before. Asked until it is: each
        // question that finds it still there says so, if the run ends first.
        if (strstr(status_now, "warm=0") && !gate_command(c, arch, words, 1, "push it first"))
            break;
    }

    // The whole of `update`, with our own client unable to talk to the base:
    // the one kept with it stages and reboots, ours commits the new system.
    setenv("VX_TEST_OLD_BASE", "1", 1);
    const char *e = gate_command(c, arch, (const char *const[]){"update", "test", from, nullptr}, 0,
                                 "its base's client stages");
    unsetenv("VX_TEST_OLD_BASE");
    if (e)
        return e;
    STATUS("slot=a");
    HAS("state=committed");
    HAS("confirmed=1");

    // A warm boot from a trial: what runs is in no slot, so `commit` keeps the
    // warm boot from its deadline and commits nothing (M05-3 §3.3).
    RUN("staged", "update", "test", "--stage", from);
    RUN("ok", "reboot", "test");
    STATUS("slot=b");
    HAS("trial=1");
    RUN("no slot committed", "warmboot", "test", fmt("kernel=%s/kernel.elf", dir),
        fmt("bootfs=%s/bootfs.img", dir));
    STATUS("warm=1");
    HAS("state=trial");
    HAS("deadline=0"); // kept; `confirmed` stays 0 until a reset (M05-3 §3.4)
    RUN("no slot committed", "commit", "test", commit);
    STATUS("state=trial");
    // The running trial is given up: the good slot is next.
    RUN("ok", "rollback", "test");
    STATUS("slot=a");
    HAS("state=failed");
    return nullptr;
}
