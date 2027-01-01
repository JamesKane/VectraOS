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
#include <time.h>
#include <unistd.h>
#include "keep.h"
#include "ops.h"

static const char usage[] = "usage: vx batch NODE FILE [record=PATH]\n"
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
        int status = step(node, line);
        add(record, commit, node, "step", line, status ? "failed" : "ok", monotonic() - began);
        status ? failed++ : passed++;
    }
    printf("vx: batch: %s: %u passed, %u failed, %u skipped; host-OS boots recorded for it: %u\n",
           commit, passed, failed, skipped,
           keep_record_count(record, commit, "host-os-boot", nullptr));
    return failed ? 1 : 0;
}

int record_command(int argc, char **argv)
{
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
