// SPDX-License-Identifier: BSD-2-Clause
// The one thread that waits for services: it tells a server of a badge on its
// ctl (system §5.1), gets programs from bootfs, and writes shutdown lines. The
// loop gives it one job at a time and hears when it is done, so a server that
// hangs, or faults, is still dealt with.
#include <ns/ns.h>
#include <stdatomic.h>
#include "internal.h"
#include "push.h"

#define CALL_WAIT (UINT64_C(5) * SUPER_SECOND)

static struct ns *ns;
static bool mounted[UNITS_MAX], bootfs_mounted;

static struct {
    uint64_t ticket;
    struct handle badge;
    struct job_write write;
} connects[8];
static unsigned connect_count;

static bool mount_server(int server, const char *path)
{
    struct handle mine = {};
    return vx_duplicate(L.unit[server].admin, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL,
                        &mine) == VX_OK &&
           ns_mount(ns, mine, "", path, NS_REPLACE, 0) == 0;
}

// "/s/<server>/<file>", mounting the server the first time.
static bool path_in(int server, const char *file, char out[NS_PATH_MAX])
{
    char at[16];
    size_t n = vx_snprintf(at, sizeof at, "/s/%u", (unsigned)server);
    at[n] = '\0';
    if (!mounted[server])
        mounted[server] = mount_server(server, at);
    n = vx_snprintf(out, NS_PATH_MAX, "%s/%s", at, file);
    out[n < NS_PATH_MAX ? n : NS_PATH_MAX - 1] = '\0';
    return mounted[server];
}

static void write_line(int server, const char *file, const char *text)
{
    static char path[NS_PATH_MAX];
    int32_t result =
        path_in(server, file, path) ? ns_write_file(ns, path, text, strlen(text)) : NODE_ERROR_IO;
    if (result)
        vx_print("launcher: %s: writing %s: %d", L.unit[server].m->service, file, result);
}

static void run(struct job *job)
{
    for (unsigned i = 0; i < job->writes; i++)
        write_line(job->write[i].server, "ctl", job->write[i].text);
    if (job->kind == JOB_SHUTDOWN)
        write_line(job->unit, job->file, job->text);
    // A pushed program (push.c) may be linked to the system's libraries.
    bool libraries = job->kind == JOB_PUSH && !vx_images_find(&L.images, VX_IMAGE_LOADER);
    if (libraries ||
        (job->kind == JOB_START && job->fetch[0] && !vx_images_find(&L.images, job->fetch + 1))) {
        if (!bootfs_mounted) {
            for (unsigned i = 0; i < L.units; i++) {
                if (L.unit[i].bootfs)
                    bootfs_mounted = mount_server((int)i, "/");
            }
        }
        if (libraries) {
            job->result = vx_images_from_ns(&L.images, vx_self(), ns, "/lib/ld");
            if (job->result)
                vx_print("launcher: the loader from bootfs: %d", job->result);
            return;
        }
        job->result = vx_images_from_ns(&L.images, vx_self(), ns, job->fetch);
        if (job->result)
            vx_print("launcher: %s from bootfs: %d", job->fetch, job->result);
    }
}

static int work(void *arg)
{
    (void)arg;
    ns = ns_new(&(struct ns_config){.self = vx_self(), .timeout = CALL_WAIT});
    if (!ns)
        vx_exits(2, "launcher: no memory");
    for (;;) {
        uint64_t bits = 0;
        if (vx_signal_wait(L.job_signal, 1, 0, 0, &bits) != VX_OK || !bits)
            continue;
        run(&L.job);
        atomic_store(&L.job_done, true);
        dispatch_wake(&L.loop);
    }
}

void worker_start(void)
{
    if (vx_signal_create(&L.job_signal) != VX_OK ||
        vx_thread_spawn(&L.worker, work, nullptr,
                        &(struct vx_thread_options){.stack_size = 256 * 1024}) != VX_OK)
        vx_exits(2, "launcher: no worker");
}

static void give(void)
{
    L.busy = true;
    atomic_store(&L.job_done, false);
    vx_signal_raise(L.job_signal, 1);
}

void worker_connect(uint64_t ticket, struct handle badge, const struct job_write *write)
{
    if (connect_count == sizeof connects / sizeof *connects) {
        vx_close(&badge);
        nodetree_mint_done(L.tree, ticket, VX_LIMIT, (struct handle){});
        return;
    }
    connects[connect_count].ticket = ticket;
    connects[connect_count].badge = badge;
    connects[connect_count++].write = *write;
}

bool worker_feed(void)
{
    if (L.busy)
        return false;
    struct job *job = &L.job;
    if (L.revokes) {
        *job = (struct job){.kind = JOB_REVOKE};
        unsigned taken = 0;
        for (; taken < L.revokes && job->writes < MANIFEST_WIRES_MAX; taken++) {
            const struct revoke *r = &L.revoke[taken];
            if (!L.unit[r->server].domain.value)
                continue; // gone, and its records with it
            struct job_write *w = &job->write[job->writes++];
            w->server = (int)r->server;
            size_t n =
                vx_snprintf(w->text, sizeof w->text, "revoke %llu", (unsigned long long)r->cookie);
            w->text[n] = '\0';
        }
        L.revokes -= taken;
        for (unsigned i = 0; i < L.revokes; i++)
            L.revoke[i] = L.revoke[i + taken];
        if (job->writes) {
            give();
            return false;
        }
    }
    for (unsigned u = 0; u < L.units; u++) {
        if (L.unit[u].shutdown_due) {
            L.unit[u].shutdown_due = false;
            *job = (struct job){.kind = JOB_SHUTDOWN,
                                .unit = (int)u,
                                .instance = L.unit[u].instance,
                                .file = L.unit[u].m->shutdown_file,
                                .text = L.unit[u].m->shutdown_text};
            give();
            return false;
        }
    }
    if (connect_count) {
        connect_count--;
        *job = (struct job){.kind = JOB_SRV,
                            .writes = 1,
                            .ticket = connects[connect_count].ticket,
                            .badge = connects[connect_count].badge};
        job->write[0] = connects[connect_count].write;
        give();
        return false;
    }
    if (push_job(job)) {
        give();
        return false;
    }
    for (unsigned u = 0; u < L.units; u++) {
        if (!L.unit[u].start_due)
            continue;
        unit_job((int)u, job);
        char name[VX_IMAGE_PATH_MAX];
        unit_path((int)u, name);
        if (!job->writes && vx_images_find(&L.images, name)) {
            unit_launch((int)u);
            return true;
        }
        give();
        return false;
    }
    return false;
}

// On the loop, after dispatch_wake.
void worker_done(void *ctx)
{
    (void)ctx;
    if (!L.busy || !atomic_load(&L.job_done))
        return;
    L.busy = false;
    struct job *job = &L.job;
    bool current = job->kind != JOB_SRV && job->kind != JOB_REVOKE && job->kind != JOB_PUSH &&
                   L.unit[job->unit].instance == job->instance;
    if (job->kind == JOB_START && current && L.unit[job->unit].start_due)
        unit_launch(job->unit);
    else if (job->kind == JOB_SHUTDOWN && current)
        super_shutdown_answered(&L.super, launcher_now(), job->unit, job->instance);
    else if (job->kind == JOB_PUSH)
        push_job_done();
    else if (job->kind == JOB_SRV)
        nodetree_mint_done(L.tree, job->ticket, VX_OK, job->badge);
    launcher_pump();
}
