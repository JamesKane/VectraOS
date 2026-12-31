// SPDX-License-Identifier: BSD-2-Clause
// The device manager (drivers §3, §4).
//
//   status  one line a device (§3.8):
//             pci:SSSS:BB:DD.F ids=VVVV:DDDD class=CC.SS.PP state=unbound
//   ctl     the endpoint holder's: grant records (nodeserve_command)
//
// Started with the lease on all hardware (VX_START_LEASE), where the firmware's
// tables start ("rsdp N") and the endpoint to serve. Each other argument is one
// grant command.
#include "devmgr.h"
#include <nodeserve/nodeserve.h>
#include <rt/format.h>
#include <rt/string.h>

static struct {
    struct machine machine;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
} devmgr;

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    const struct machine *m = &devmgr.machine;
    for (size_t i = 0; i < m->functions; i++) {
        const struct pci_function *f = &m->function[i];
        nodetree_printf(out,
                        "pci:%04x:%02x:%02x.%x ids=%04x:%04x class=%02x.%02x.%02x "
                        "state=unbound\n",
                        f->segment, f->bus, f->device, f->function, f->vendor, f->id, f->class_code,
                        f->subclass, f->progif);
    }
    if (m->left_out)
        nodetree_printf(out, "left-out=%llu\n", (unsigned long long)m->left_out);
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(devmgr.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&devmgr.serve, text, n);
}

static bool number(const char *s, uint64_t *out)
{
    uint64_t v = 0;
    if (!*s)
        return false;
    for (; *s; s++) {
        if (*s < '0' || *s > '9' || v > (UINT64_MAX - 9) / 10)
            return false;
        v = v * 10 + (uint64_t)(*s - '0');
    }
    *out = v;
    return true;
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    devmgr.machine.lease = vx_startup_handle(VX_START_LEASE);
    uint64_t rsdp = 0;
    for (unsigned i = 1; vx_arg(i); i++)
        if (!strncmp(vx_arg(i), "rsdp ", 5))
            (void)number(vx_arg(i) + 5, &rsdp);
    if (!endpoint.value || !devmgr.machine.lease.value)
        vx_exits(1, "devmgr: no lease or endpoint");
    bool found = discover(&devmgr.machine, rsdp);
    vx_print("devmgr: %llu functions on %u segments", (unsigned long long)devmgr.machine.functions,
             devmgr.machine.segments);
    vx_print("vx-check: devmgr.discovery %s", found && devmgr.machine.functions ? "pass" : "fail");

    devmgr.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!devmgr.tree)
        vx_exits(2, "devmgr: no memory");
    struct treenode *root = nodetree_root(devmgr.tree);
    if (!nodetree_add_text(root, "status", status, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr))
        vx_exits(2, "devmgr: no memory");
    if (dispatch_init(&devmgr.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&devmgr.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                  .endpoint = endpoint,
                                                                  .tree = devmgr.tree,
                                                                  .dispatcher = &devmgr.loop}) !=
            VX_OK)
        vx_exits(2, "devmgr: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (strncmp(vx_arg(i), "rsdp ", 5) &&
            nodeserve_command(&devmgr.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("devmgr: refused '%s'", vx_arg(i));
    }
    dispatch_run(&devmgr.loop);
    vx_exits(3, "devmgr: the loop ended");
}
