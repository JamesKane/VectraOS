// SPDX-License-Identifier: BSD-2-Clause
// What tests/m5/svc/importcheck expects to find.
#include <errno.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

#include "gatetest.h"
#include "importtest.h"
#include "serve.h"

#define BIG 100000

int import_listen(uint16_t *port)
{
    *port = 0;
    return serve_listen(nullptr, port);
}

// The file whose being there lets the host answer again after it has dropped.
static const char *release_of(struct config *c, const char *arch)
{
    return fmt("%s/%s/gate-%s/redial", c->build_dir, c->variant, arch);
}

void import_release(struct config *c, const char *arch)
{
    write_file(release_of(c, arch), "", 0);
}

int import_serve(struct config *c, const char *arch, int listener)
{
    const char *release = release_of(c, arch);
    (void)unlink(release);
    (void)unlink(fmt("%s.dropped", release));
    const char *dir = fmt("%s/%s/gate-%s/served", c->build_dir, c->variant, arch);
    struct list rm = {};
    push(&rm, "/bin/rm");
    push(&rm, "-rf");
    push(&rm, dir);
    run_checked(&rm);
    static char big[BIG];
    for (size_t i = 0; i < BIG; i++)
        big[i] = (char)(uint8_t)(i * 31 + (i >> 8));
    const struct {
        const char *name, *data;
        size_t size;
    } files[] = {{"hello", "hello from the host\n", 20},
                 {"sub/deep", "deeper\n", 7},
                 {"big", big, BIG},
                 {"boom", "never read\n", 11}};
    for (size_t i = 0; i < sizeof files / sizeof *files; i++) {
        const char *path = fmt("%s/%s", dir, files[i].name);
        make_dirs(path);
        write_file(path, files[i].data, files[i].size);
    }
    if (symlink("/", fmt("%s/outside", dir)))
        die("cannot make a link");
    uint8_t node[NOISE_KEY];
    gate_node_public(node);
    fflush(stdout);
    fflush(stderr);
    int pid = fork();
    if (pid < 0)
        die("cannot fork");
    if (!pid)
        serve_run(listener, node, dir, "boom", release);
    close(listener);
    return pid;
}
