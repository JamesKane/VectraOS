// SPDX-License-Identifier: BSD-2-Clause
// R12: the client built with each committed base is kept until a newer base is
// committed, in $VX_HOME/base/<node>/. It is used where this tree's client
// cannot talk to the node: after a change to the wire, the node still runs the
// base, and the kept client stages and reboots it into the new system.
#include <sys/wait.h>
#include <unistd.h>
#include "keep.h"
#include "ops.h"

const char *vx_self_path;

static char *dir_of(const char *node)
{
    if (!*node || strchr(node, '/') || *node == '.')
        die("'%s' is no node's name", node);
    return fmt("%s/base/%s", remote_home(), node);
}

void base_staged(const char *node, const char *stamp, const struct remote_file *file,
                 unsigned files)
{
    // A kept client records nothing: the client of the new base is not it.
    if (getenv("VX_KEPT"))
        return;
    const uint8_t *kernel = nullptr, *bootfs = nullptr;
    size_t kernel_size = 0, bootfs_size = 0;
    for (unsigned i = 0; i < files; i++) {
        if (!strcmp(file[i].name, "kernel.elf"))
            kernel = file[i].data, kernel_size = file[i].size;
        if (!strcmp(file[i].name, "bootfs.img"))
            bootfs = file[i].data, bootfs_size = file[i].size;
    }
    char set[KEEP_HEX];
    if (!keep_set_digest(kernel, kernel_size, bootfs, bootfs_size, set) ||
        !keep_staged(dir_of(node), stamp, vx_self_path, set))
        fprintf(stderr, "vx: the client cannot be kept for %s\n", stamp);
}

void base_committed(const char *node, const char *stamp)
{
    if (keep_committed(dir_of(node), stamp))
        printf("vx: this client is kept with %s's base %s\n", node, stamp);
}

const char *base_client(const char *node)
{
    char path[1200];
    if (getenv("VX_KEPT") || !keep_client(dir_of(node), path, sizeof path))
        return nullptr;
    size_t a = 0, b = 0;
    const char *kept = read_file(path, &a), *self = read_file(vx_self_path, &b);
    // The same bytes would say the same.
    if (!getenv("VX_TEST_OLD_BASE") && kept && self && a == b && !memcmp(kept, self, a))
        return nullptr;
    return fmt("%s", path);
}

static int start_kept(const char *client, const char *const *words, int out)
{
    struct list a = {};
    push(&a, client);
    for (; *words; words++)
        push(&a, *words);
    setenv("VX_KEPT", "1", 1);
    const char *old = getenv("VX_TEST_OLD_BASE");
    unsetenv("VX_TEST_OLD_BASE");
    int pid = spawn(a.v, out, out);
    unsetenv("VX_KEPT");
    if (old)
        setenv("VX_TEST_OLD_BASE", "1", 1);
    return pid;
}

int base_run(const char *client, const char *const *words, char *out, size_t cap)
{
    fflush(stdout);
    if (!out)
        return wait_child(start_kept(client, words, -1));
    int fd[2];
    if (pipe(fd))
        die("cannot make a pipe");
    int pid = start_kept(client, words, fd[1]);
    close(fd[1]);
    size_t n = 0;
    char more[512];
    for (ssize_t got; (got = read(fd[0], more, sizeof more)) > 0;) {
        size_t k = (size_t)got < cap - 1 - n ? (size_t)got : cap - 1 - n;
        memcpy(out + n, more, k);
        n += k;
    }
    out[n] = '\0';
    close(fd[0]);
    return wait_child(pid);
}

void base_fallback(const char *node, int argc, char **argv)
{
    const char *client = base_client(node);
    if (!client)
        return;
    static char text[16384];
    if (push_status(node, text, sizeof text, 0) != NODE_WILL_NOT_TALK)
        return;
    if (base_run(client, (const char *const[]){"status", node, nullptr}, text, sizeof text))
        return; // it does no better: this one says what is wrong
    fprintf(stderr, "vx: this client cannot talk to %s; using the one kept with its base\n", node);
    const char *words[64];
    if (argc >= 64)
        die("too many arguments");
    for (int i = 0; i < argc; i++)
        words[i] = argv[i];
    words[argc] = nullptr;
    exit(base_run(client, words, nullptr, 0));
}
