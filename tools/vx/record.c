// SPDX-License-Identifier: BSD-2-Clause
// The batch runner and the record of runs (remote-loop §3.1, §9): each step and
// its result against the commit of the tree, and each boot through a host OS
// with its reason, which nothing can see for itself. The record is
// hardware/runs.tsv, or record=PATH. The board's own (the serial capture, asking
// the person, what a session holds) is `vx board test`, of M6.
//
// A batch is a file of vx commands without the node, which is put after the
// command: "status", "run hello", "warmboot kernel=K bootfs=B", "update".
// Lines starting with # are comments. The first failure ends the run; the steps
// after it are recorded as skipped.
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include "keep.h"
#include "ops.h"

static const char usage[] = "usage: vx batch NODE FILE [record=PATH]\n"
                            "       vx board test NODE FILE serial=DEVICE [record=PATH]\n"
                            "       vx host-boot NODE REASON... [record=PATH]\n"
                            "       vx record [record=PATH]";

// The first line of what git says; "" if it says nothing or is not there.
static const char *git(const char *const *words)
{
    struct list l = {};
    push(&l, "/usr/bin/env");
    push(&l, "git");
    for (; *words; words++)
        push(&l, *words);
    char *out = capture(&l);
    out[strcspn(out, "\n")] = '\0';
    return out;
}

// The commit, and "-dirty" if the tree is not it. The record's own default file
// is written by every run and does not count.
static const char *commit_now(void)
{
    const char *head = git((const char *const[]){"rev-parse", "--short=12", "HEAD", nullptr});
    const char *changed = git((const char *const[]){"status", "--porcelain", "--", ".",
                                                    ":(exclude)hardware/runs.tsv", nullptr});
    return fmt("%s%s", head, *changed ? "-dirty" : "");
}

static const char *date_now(void)
{
    time_t t = time(nullptr);
    struct tm tm;
    char text[32] = "";
    gmtime_r(&t, &tm);
    (void)strftime(text, sizeof text, "%Y-%m-%dT%H:%M:%SZ", &tm);
    return fmt("%s", text);
}

static void add(const char *path, const char *commit, const char *node, const char *kind,
                const char *what, const char *result, double took)
{
    if (!keep_record(path, date_now(), commit, node, kind, what, result, took))
        die("%s: cannot record", path);
}

static double monotonic(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

// One step: `vx <command> <node> <rest>`, its output as it comes.
static int step(const char *node, const char *line)
{
    struct list a = {};
    push(&a, vx_self_path);
    char *words = fmt("%s", line), *at = nullptr;
    for (char *w = strtok_r(words, " \t", &at); w; w = strtok_r(nullptr, " \t", &at)) {
        push(&a, w);
        if (a.n == 2)
            push(&a, node);
    }
    fflush(stdout);
    return wait_child(spawn(a.v, -1, -1));
}

// ---- the board: the serial console, and the person ----

// Where the capture is written, and how far the steps have read it. Null: a
// plain batch.
static const char *serial_log;
static size_t serial_read;

// A child that appends what the console says to log until it is ended. 115200,
// 8N1, nothing done to the bytes.
static int capture_serial(const char *device, const char *log)
{
    int in = open(device, O_RDONLY | O_NOCTTY | O_NONBLOCK);
    if (in < 0)
        die("%s: %s", device, strerror(errno));
    struct termios t;
    if (!tcgetattr(in, &t)) {
        cfmakeraw(&t);
        t.c_cflag |= CLOCAL | CREAD;
        (void)cfsetspeed(&t, B115200);
        if (tcsetattr(in, TCSANOW, &t))
            die("%s: cannot set 115200", device);
    }
    (void)fcntl(in, F_SETFL, 0);
    make_dirs(log);
    int out = open(log, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (out < 0)
        die("%s: %s", log, strerror(errno));
    int pid = fork();
    if (pid < 0)
        die("cannot capture");
    if (!pid) {
        char bytes[512];
        for (;;) {
            ssize_t n = read(in, bytes, sizeof bytes);
            if (n > 0 && write(out, bytes, (size_t)n) != n)
                _exit(1);
            if (!n)
                usleep(100000);
            if (n < 0 && errno != EINTR)
                _exit(1);
        }
    }
    close(in);
    close(out);
    return pid;
}

static bool ask(const char *what)
{
    printf("\nvx: NEEDS YOU: %s\nvx: Enter when done, or n and Enter if it did not happen: ", what);
    fflush(stdout);
    // A QEMU run killed in an earlier step leaves the terminal non-blocking, and
    // the read would then answer no for the person.
    int flags = fcntl(STDIN_FILENO, F_GETFL);
    if (flags >= 0)
        (void)fcntl(STDIN_FILENO, F_SETFL, flags & ~O_NONBLOCK);
    char answer[64];
    return fgets(answer, sizeof answer, stdin) && answer[0] != 'n' && answer[0] != 'N';
}

// Until the console, from where the last such step matched, says text. The person
// ends a wait that will not end.
static bool hear(const char *text)
{
    printf("vx: waiting for the console to say: %s\n", text);
    fflush(stdout);
    for (;;) {
        size_t n = 0;
        char *all = read_file(serial_log, &n);
        for (size_t at = serial_read, k = strlen(text); all && at + k <= n; at++) {
            if (!memcmp(all + at, text, k)) {
                serial_read = at + k;
                free(all);
                return true;
            }
        }
        free(all);
        usleep(200000);
    }
}

// `cut STEP`: STEP is an update that stops part way and says so on the console
// (a debug base started with --cuts); the person then pulls the power, and STEP,
// which has nobody to hear from, is ended.
static bool cut(const char *node, const char *line)
{
    fflush(stdout);
    int pid = fork();
    if (pid < 0)
        die("cannot run the step");
    if (!pid) {
        (void)setpgid(0, 0); // and what it runs, ended together
        _exit(step(node, line));
    }
    (void)setpgid(pid, pid);
    (void)hear("esp: test: cut here");
    bool done = ask("Pull the board's power now, wait five seconds and plug it in");
    (void)kill(-pid, SIGKILL);
    (void)wait_child(pid);
    return done;
}

static int batch(const char *node, const char *file, const char *record)
{
    char *text = read_file(file, nullptr);
    if (!text)
        die("cannot read %s", file);
    // Of the tree as the batch began: the record itself dirties it.
    const char *commit = commit_now();
    unsigned passed = 0, failed = 0, skipped = 0;
    char *at = nullptr;
    for (char *line = strtok_r(text, "\n", &at); line; line = strtok_r(nullptr, "\n", &at)) {
        line += strspn(line, " \t");
        if (!*line || *line == '#')
            continue;
        if (failed) {
            add(record, commit, node, "step", line, "skipped", 0);
            skipped++;
            continue;
        }
        printf("vx: batch: %s\n", line);
        double began = monotonic();
        int status;
        // `! STEP`: one that is to fail, as a warm boot that panics is.
        if (*line == '!')
            status = !step(node, line + 1);
        else if (serial_log && !strncmp(line, "ask ", 4))
            status = !ask(line + 4);
        else if (serial_log && !strncmp(line, "cut ", 4))
            status = !cut(node, line + 4);
        else if (serial_log && !strncmp(line, "serial ", 7))
            status = !hear(line + 7);
        else
            status = step(node, line);
        add(record, commit, node, "step", line, status ? "failed" : "ok", monotonic() - began);
        status ? failed++ : passed++;
    }
    printf("vx: batch: %s: %u passed, %u failed, %u skipped; host-OS boots recorded for it: %u\n",
           commit, passed, failed, skipped,
           keep_record_count(record, commit, "host-os-boot", nullptr));
    return failed ? 1 : 0;
}

static int board_test(const char *node, const char *file, const char *device, const char *record)
{
    char stamp[32] = "";
    time_t t = time(nullptr);
    struct tm tm;
    gmtime_r(&t, &tm);
    (void)strftime(stamp, sizeof stamp, "%Y%m%dT%H%M%SZ", &tm);
    serial_log = fmt("%s/hardware/serial/%s-%s.log", tree_root(), stamp, commit_now());
    int pid = capture_serial(device, serial_log);
    printf("vx: the serial console is captured in %s\n", serial_log);
    int status = batch(node, file, record);
    kill(pid, SIGTERM);
    (void)wait_child(pid);
    return status;
}

int record_command(int argc, char **argv)
{
    if (!strcmp(argv[0], "board")) {
        const char *record = nullptr, *device = nullptr;
        if (argc < 4 || strcmp(argv[1], "test") != 0)
            die("%s", usage);
        for (int i = 4; i < argc; i++) {
            if (!strncmp(argv[i], "serial=", 7))
                device = argv[i] + 7;
            else if (!strncmp(argv[i], "record=", 7))
                record = argv[i] + 7;
            else
                die("%s", usage);
        }
        if (!device)
            die("%s", usage);
        return board_test(argv[2], argv[3], device,
                          record ? record : fmt("%s/hardware/runs.tsv", tree_root()));
    }
    bool run = !strcmp(argv[0], "batch"), boot = !strcmp(argv[0], "host-boot"),
         show = !strcmp(argv[0], "record");
    if (!run && !boot && !show)
        return -1;
    const char *record = fmt("%s/hardware/runs.tsv", tree_root()), *word[32];
    int n = 0;
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "record=", 7))
            record = argv[i] + 7;
        else if (n < 32)
            word[n++] = argv[i];
        else
            die("%s", usage);
    }
    if (run && n == 2)
        return batch(word[0], word[1], record);
    if (boot && n >= 2) {
        char *reason = fmt("%s", word[1]);
        for (int i = 2; i < n; i++)
            reason = fmt("%s %s", reason, word[i]);
        const char *commit = commit_now();
        add(record, commit, word[0], "host-os-boot", reason, "-", 0);
        printf("vx: recorded; host-OS boots for %s: %u\n", commit,
               keep_record_count(record, commit, "host-os-boot", nullptr));
        return 0;
    }
    if (show && !n) {
        const char *commit = commit_now();
        printf("vx: %s: %u steps passed, %u failed, %u skipped, %u host-OS boots\n", commit,
               keep_record_count(record, commit, "step", "ok"),
               keep_record_count(record, commit, "step", "failed"),
               keep_record_count(record, commit, "step", "skipped"),
               keep_record_count(record, commit, "host-os-boot", nullptr));
        printf("vx: in all: %u host-OS boots\n",
               keep_record_count(record, nullptr, "host-os-boot", nullptr));
        return 0;
    }
    die("%s", usage);
}
