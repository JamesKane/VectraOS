// SPDX-License-Identifier: BSD-2-Clause
// `vx update NODE`, the whole of platform §3.5: push, update, reboot, reconnect
// and commit, or say that the node fell back.
#include <time.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <gateconn/gateconn.h>
#include "ops.h"

#define ATTEMPT (GC_SECOND * 3)
// What a trial may cost: each try is a boot and its deadline (platform §4.2).
#define TRY_TIME 150u

static uint64_t seconds(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec;
}

// The value after the first `name=` that starts a word of a status; "" if none.
static const char *said(const char *text, const char *name)
{
    size_t k = strlen(name);
    for (const char *at = text; (at = strstr(at, name)); at += k) {
        if (at != text && at[-1] != ' ' && at[-1] != '\n')
            continue;
        if (at[k] == '=')
            return fmt("%.*s", (int)strcspn(at + k + 1, " \n"), at + k + 1);
    }
    return "";
}

// The node's status, by this client or else by the base's. False if neither has
// it now.
static bool status(const char *node, char *out, size_t cap)
{
    if (push_status(node, out, cap, ATTEMPT) == NODE_OK_ANSWER)
        return true;
    const char *client = base_client(node);
    return client && !base_run(client, (const char *const[]){"status", node, nullptr}, out, cap) &&
           strstr(out, "slot=");
}

// The files on disk, for the base's client to push.
static const char *lay_out(const char *node, const struct remote_file *file, unsigned files)
{
    const char *dir = fmt("%s/build/host/staged-%s", tree_root(), node);
    for (unsigned i = 0; i < files; i++) {
        const char *path = fmt("%s/%s", dir, file[i].name);
        make_dirs(path);
        write_file(path, file[i].data, file[i].size);
    }
    return dir;
}

static const char *stamp_of(const struct remote_file *file, unsigned files)
{
    struct bootimg_entry e;
    for (unsigned i = 0; i < files; i++)
        if (!strcmp(file[i].name, "bootfs.img") &&
            bootimg_find(file[i].data, file[i].size, "etc/stamp", &e))
            return fmt("%.*s", (int)e.size, (const char *)e.data);
    die("the boot image has no stamp");
}

int flow_update(const char *node, const char *const *settings, unsigned count,
                const struct remote_file *file, unsigned files, bool stage_only)
{
    const char *mode = "confirmed";
    unsigned tries = 3;
    for (unsigned i = 0; i < count; i++) {
        if (!strncmp(settings[i], "mode=", 5))
            mode = settings[i] + 5;
        if (!strncmp(settings[i], "tries=", 6))
            tries = (unsigned)strtoul(settings[i] + 6, nullptr, 10);
    }
    const char *stamp = stamp_of(file, files);
    static char text[16384];
    const char *client = nullptr; // the base's, where ours cannot talk
    enum node_answer answer = push_status(node, text, sizeof text, 0);
    if (answer == NODE_WILL_NOT_TALK && (client = base_client(node)) &&
        base_run(client, (const char *const[]){"status", node, nullptr}, text, sizeof text))
        client = nullptr;
    if (answer != NODE_OK_ANSWER && !client)
        die("%s: no status", node);
    char *was = fmt("%s", said(text, "slot"));
    // A base committed without us, by `auto` or by hand, is the base all the
    // same.
    if (!strcmp(said(text, "state"), "committed") && !strcmp(said(text, "warm"), "0"))
        base_committed(node, said(text, "build"));

    if (client) {
        fprintf(stderr, "vx: this client cannot talk to %s; its base's client stages\n", node);
        // This client's own checks come first: the faults are this tree's.
        struct remote_file kernel = {}, bootfs = {};
        for (unsigned i = 0; i < files; i++) {
            if (!strcmp(file[i].name, "kernel.elf"))
                kernel = file[i];
            if (!strcmp(file[i].name, "bootfs.img"))
                bootfs = file[i];
        }
        remote_set_check(bootfs.data, bootfs.size);
        faults_gate(node, &kernel, &bootfs);
        const char *words[12] = {"update", node, "--stage", "--no-faults",
                                 fmt("from=%s", lay_out(node, file, files))};
        for (unsigned i = 0; i < count && i < 4; i++)
            words[5 + i] = settings[i];
        if (base_run(client, words, nullptr, 0))
            return 1;
    } else if (remote_update(node, settings, count, file, files)) {
        return 1;
    }
    base_staged(node, stamp, file, files);
    if (stage_only)
        return 0;

    if (client) {
        if (base_run(client, (const char *const[]){"reboot", node, nullptr}, nullptr, 0))
            return 1;
    } else if (push_request(node, (const char *const[]){"reboot"}, 1, nullptr, 0)) {
        return 1;
    }
    printf("vx: %s reboots into %s; waiting for it\n", node, stamp);
    fflush(stdout);

    // The other slot means the trial, and the same one again with the trial
    // failed means it fell back.
    uint64_t until = seconds() + (uint64_t)tries * TRY_TIME + 120;
    for (;;) {
        usleep(500000);
        if (status(node, text, sizeof text)) {
            bool moved = strcmp(said(text, "slot"), was) != 0;
            if (moved && !strcmp(said(text, "build"), stamp))
                break;
            if (!moved && !strcmp(said(text, "state"), "failed")) {
                fprintf(stderr, "vx: %s fell back: the trial of %s failed\n", node, stamp);
                return 1;
            }
        }
        if (seconds() > until)
            die("%s did not come back", node);
    }
    printf("vx: %s is back on trial, slot %s\n", node, said(text, "slot"));
    if (!strcmp(mode, "manual")) {
        printf("vx: mode=manual: `vx commit %s stamp=%s` keeps it\n", node, stamp);
        return 0;
    }
    if (!strcmp(mode, "confirmed")) {
        const char *commit[] = {"commit", fmt("stamp=%s", stamp)};
        if (push_request(node, commit, 2, nullptr, 0))
            return 1;
    }
    // `auto` commits by itself; either way it is the record that says so.
    until = seconds() + TRY_TIME;
    while (!status(node, text, sizeof text) || strcmp(said(text, "state"), "committed") != 0) {
        if (seconds() > until)
            die("%s did not commit %s: it resets at its deadline", node, stamp);
        usleep(500000);
    }
    printf("vx: %s committed %s\n", node, stamp);
    base_committed(node, stamp);
    return 0;
}
