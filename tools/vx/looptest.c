// SPDX-License-Identifier: BSD-2-Clause
// vx on the host against a node in QEMU (M05-2, M05-4): programs pushed and
// run, what is refused, and then, with no restart of QEMU, a changed service and
// a changed kernel, each by `vx warmboot`. "Changed" is a string altered in the
// built image, not a second compile.
#include <signal.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <pushwire/pushwire.h>

#include "gatetest.h"
#include "looptest.h"
#include "remote.h"

static char *dir_of(struct config *c, const char *arch)
{
    return fmt("%s/%s/loop-%s", c->build_dir, c->variant, arch);
}

void loop_patch(uint8_t *data, size_t size, const char *from, const char *to)
{
    size_t n = strlen(from);
    if (strlen(to) != n)
        die("a patch changes the length");
    for (size_t at = 0; at + n <= size; at++) {
        if (!memcmp(data + at, from, n)) {
            memcpy(data + at, to, n);
            return;
        }
    }
    die("no \"%s\" to change", from);
}

void loop_keep(struct config *c, const char *arch, const uint8_t *kernel, size_t kernel_size,
               const uint8_t *bootfs, size_t bootfs_size, const uint8_t *changed,
               size_t changed_size)
{
    const char *dir = dir_of(c, arch);
    char *path = fmt("%s/kernel", dir);
    make_dirs(path);
    write_file(path, kernel, kernel_size);
    write_file(fmt("%s/bootfs", dir), bootfs, bootfs_size);
    write_file(fmt("%s/bootfs-service", dir), changed, changed_size);
    uint8_t *other = xalloc(kernel_size);
    memcpy(other, kernel, kernel_size);
    loop_patch(other, kernel_size, "vectra: warm boot %u\n", "vectra: warm BOOT %u\n");
    write_file(fmt("%s/kernel-changed", dir), other, kernel_size);
    free(other);
}

// Runs `vx <words...>`, whose words end with a null: it must exit with `status`
// and say `want`.
// Runs the command: its output, and its exit status.
static int output_of(char *const *v, char *out, size_t size)
{
    int fd[2];
    if (pipe(fd))
        die("cannot make a pipe");
    int pid = spawn(v, fd[1], fd[1]);
    close(fd[1]);
    size_t n = 0;
    for (;;) {
        ssize_t got = read(fd[0], out + n, size - 1 - n);
        if (got <= 0 || (n += (size_t)got) == size - 1)
            break;
    }
    out[n] = '\0';
    close(fd[0]);
    return wait_child(pid);
}

static const char *expect(struct config *c, int status, const char *want, const char *const *words)
{
    static char out[1 << 16];
    struct list a = {};
    push(&a, fmt("%s/build/host/vx", c->tools.root));
    for (; *words; words++)
        push(&a, *words);
    int got = output_of(a.v, out, sizeof out);
    if (got == status && strstr(out, want)) {
        // What the run measured.
        for (const char *line = out; *line; line += strcspn(line, "\n") + 1) {
            if (!strncmp(line, "vx: pushed", 10) || !strncmp(line, "vx: warm", 8))
                printf("%.*s\n", (int)strcspn(line, "\n"), line);
            if (!strchr(line, '\n'))
                break;
        }
        fflush(stdout);
        return nullptr;
    }
    fprintf(stderr, "vx: loop: `vx %s` exited %d, expected %d and \"%s\":\n%s\n",
            a.n > 1 ? a.v[1] : "", got, status, want, out);
    return "a command did not answer as expected";
}

#define RUN(status, want, ...)                                                                     \
    do {                                                                                           \
        const char *e = expect(c, status, want, (const char *const[]){__VA_ARGS__, nullptr});      \
        if (e)                                                                                     \
            return e;                                                                              \
    } while (0)

// Runs a program once the run before it is done with: gate has one at a time,
// and says "is going on" until it has dealt with the last, however long that
// takes it. The run's limit ends a wait that never does.
static const char *run_when_free(struct config *c, int status, const char *want,
                                 const char *const *words)
{
    for (;;) {
        struct list a = {};
        push(&a, fmt("%s/build/host/vx", c->tools.root));
        for (const char *const *w = words; *w; w++)
            push(&a, *w);
        char out[4096] = {};
        int got = output_of(a.v, out, sizeof out);
        if (got == status && strstr(out, want))
            return nullptr;
        if (!strstr(out, "is going on")) {
            fprintf(stderr, "vx: loop: `vx run` exited %d, expected %d and \"%s\":\n%s\n", got,
                    status, want, out);
            return "a command did not answer as expected";
        }
        usleep(200000);
    }
}

#define WHEN_FREE(status, want, ...)                                                               \
    do {                                                                                           \
        const char *e =                                                                            \
            run_when_free(c, status, want, (const char *const[]){__VA_ARGS__, nullptr});           \
        if (e)                                                                                     \
            return e;                                                                              \
    } while (0)

static char *text_file(const char *dir, const char *name, const char *text)
{
    char *path = fmt("%s/%s", dir, name);
    write_file(path, text, strlen(text));
    return path;
}

// A run that the host walks away from: the program is to be killed, which the
// next run shows, since one runs at a time.
static const char *walk_away(struct config *c)
{
    struct list a = {};
    push(&a, fmt("%s/build/host/vx", c->tools.root));
    push(&a, "run");
    push(&a, "test");
    push(&a, "pushed");
    push(&a, "hang");
    int fd[2];
    if (pipe(fd))
        die("cannot make a pipe");
    int pid = spawn(a.v, fd[1], fd[1]);
    close(fd[1]);
    char out[512] = {};
    size_t n = 0;
    while (!strstr(out, "pushed: hanging")) {
        ssize_t got = read(fd[0], out + n, sizeof out - 1 - n);
        if (got <= 0)
            break;
        n += (size_t)got;
    }
    bool hanging = strstr(out, "pushed: hanging");
    // While it runs, another is refused.
    const char *busy = hanging ? expect(c, 1, "is going on",
                                        (const char *const[]){"run", "test", "pushed", nullptr})
                               : nullptr;
    kill_child(pid);
    (void)wait_child(pid);
    close(fd[0]);
    if (!hanging)
        return "the program that hangs did not say so";
    return busy;
}

const char *loop_peer(struct config *c, const char *arch, uint16_t port)
{
    signal(SIGPIPE, SIG_IGN);
    gate_node(c, arch, port);
    const char *dir = dir_of(c, arch);
    const char *program = fmt("%s/%s/%s-user/pushed/pushed", c->build_dir, c->variant, arch);
    const char *program_word = fmt("bin/pushed=%s", program);

    RUN(0, "build=", "status", "test");

    // A program, with nothing but its arguments; its output and status.
    RUN(0, "pushed: self=1 status=1 notes=1 namespace=0 other=0", "run", "test", program);
    RUN(7, "pushed: leaving with 7", "run", "test", "pushed", "exit", "7");
    RUN(125, "ended not by itself", "run", "test", "pushed", "fault");
    RUN(1, "push it first", "run", "test", "nothing");

    // A manifest gives it the log service, and nothing it should not have.
    const char *with_log =
        text_file(dir, "log.manifest", "service pushed\nprogram pushed\nuse log\n");
    RUN(0, "pushed: the log service says", "run", "test", program, fmt("manifest=%s", with_log),
        "log");
    const char *with_net = text_file(dir, "net.manifest",
                                     "service pushed\nprogram pushed\nuse net\n"
                                     "grant net dial 'tcp!10.0.2.*!*'\n");
    RUN(0, "pushed: the network is there", "run", "test", program, fmt("manifest=%s", with_net),
        "net");
    static const char *const refused[] = {"resource node-key", "resource node-trust",
                                          "resource launcher", "use factotum", "use devmgr"};
    for (unsigned i = 0; i < sizeof refused / sizeof *refused; i++) {
        const char *bad =
            text_file(dir, "bad.manifest", fmt("service pushed\nprogram pushed\n%s\n", refused[i]));
        RUN(1, "may not ask for that", "push", "test", program_word,
            fmt("manifests/pushed=%s", bad));
    }

    // Another build's image: the host will not send it, and the node will not
    // take it. Then bytes that are not what was announced.
    size_t size = 0;
    uint8_t *stale = (uint8_t *)read_file(program, &size);
    if (!stale)
        return "no program to push";
    char stamp[17] = {};
    // The stamp's note is the only place the build's stamp stands in the file.
    if (!push_stamp_find(stale, size, stamp))
        return "the program has no stamp";
    char *older = fmt("%s", stamp);
    older[0] = older[0] == '0' ? '1' : '0';
    loop_patch(stale, size, stamp, older);
    char *stale_path = fmt("%s/stale", dir);
    write_file(stale_path, stale, size);
    free(stale);
    RUN(1, "nothing was pushed", "push", "test", fmt("bin/pushed=%s", stale_path));
    setenv("VX_PUSH_STAMP", older, 1);
    RUN(1, "built for another system", "push", "test", program_word);
    unsetenv("VX_PUSH_STAMP");
    setenv("VX_PUSH_CORRUPT", "1", 1);
    RUN(1, "not what was announced", "push", "test", program_word);
    unsetenv("VX_PUSH_CORRUPT");
    // The refusals took nothing away.
    RUN(3, "leaving with 3", "run", "test", "pushed", "exit", "3");

    const char *failure = walk_away(c);
    if (failure)
        return failure;
    WHEN_FREE(4, "leaving with 4", "run", "test", "pushed", "exit", "4");

    // One that is gone before its program is even started: nothing may be left
    // running.
    if ((failure = gate_drop_run(port)))
        return failure;
    WHEN_FREE(4, "leaving with 4", "run", "test", "pushed", "exit", "4");
    // More runs than gate has fids for: none of them keeps one.
    for (unsigned i = 0; i < 260; i++)
        RUN(0, "leaving with 0", "run", "test", "pushed", "exit", "0");

    // A warm boot into a changed service, then into a changed kernel.
    RUN(0, "confirmed", "warmboot", "test", fmt("kernel=%s/kernel", dir),
        fmt("bootfs=%s/bootfs-service", dir));
    RUN(0, "warm 1", "status", "test");
    // What was pushed went with the system it was pushed to.
    RUN(1, "push it first", "run", "test", "pushed");
    RUN(5, "leaving with 5", "run", "test", program, "exit", "5");
    RUN(0, "confirmed", "warmboot", "test", fmt("kernel=%s/kernel-changed", dir),
        fmt("bootfs=%s/bootfs-service", dir));
    RUN(0, "warm 2", "status", "test");
    RUN(6, "leaving with 6", "run", "test", program, "exit", "6");

    char hex[2 * 32 + 1] = {};
    gate_done_key(hex);
    RUN(0, "in memory only", "trust", "test", hex, "terminal", "done");
    return nullptr;
}
