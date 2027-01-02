// SPDX-License-Identifier: BSD-2-Clause
// The device manager (drivers §3, §4).
//
//   status  one line a device (§3.8):
//             pci:SSSS:BB:DD.F ids=VVVV:DDDD class=CC.SS.PP state=unbound
//   ctl     the endpoint holder's: grant records (nodeserve_command), and
//           "shutdown". "restart NAME" (and a debug build's words) are the
//           holder's or a client's granted `ctl`: `grant devmgr ctl`.
//
// Started with the lease on all hardware (VX_START_LEASE), where the firmware's
// tables start ("rsdp N") and the endpoint to serve. Each other argument is one
// grant command.
#include <drv/drv.h>
#include "devmgr.h"
#include <acpidev/acpidev.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>

static struct {
    struct machine machine;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
} devmgr;

uint64_t devmgr_now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

struct ns *devmgr_ns(void)
{
    static struct ns *ns;
    if (!ns)
        ns = ns_from_startup();
    return ns;
}

static uint32_t acpi_devices(const struct machine *m)
{
    const struct acpidev_header *h = m->acpi;
    return h ? h->count : 0;
}

// The records acpid gave (M06-1 §4.3): a line a device, then one a resource.
static void acpi_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    static const char *const kinds[] = {"mem", "io", "bus", "irq"};
    const void *answer = devmgr.machine.acpi;
    const struct acpidev_record *r = nullptr;
    while (answer && (r = acpidev_next(answer, r))) {
        nodetree_printf(out, "%s hid=%s uid=%s status=%x\n", r->path, *r->hid ? r->hid : "-",
                        *r->uid ? r->uid : "-", r->status);
        for (unsigned i = 0; i < r->resources; i++) {
            const struct acpidev_resource *x = &acpidev_resources(r)[i];
            nodetree_printf(out, "  %s %llx %llx\n", kinds[x->kind], (unsigned long long)x->base,
                            (unsigned long long)x->length);
        }
    }
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    const struct machine *m = &devmgr.machine;
    for (size_t i = 0; i < m->functions; i++) {
        const struct pci_function *f = &m->function[i];
        char bound[96];
        drivers_describe(i, bound, sizeof bound);
        nodetree_printf(out, "pci:%04x:%02x:%02x.%x ids=%04x:%04x class=%02x.%02x.%02x%s\n",
                        f->segment, f->bus, f->device, f->function, f->vendor, f->id, f->class_code,
                        f->subclass, f->progif, *bound ? bound : " state=unbound");
    }
    nodetree_printf(out, "acpi devices=%u windows=%s\n", acpi_devices(m),
                    m->windows_known ? "known" : "unknown");
    if (m->left_out)
        nodetree_printf(out, "left-out=%llu\n", (unsigned long long)m->left_out);
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    static char name[48];
    // Before a warm boot or power off: every driver stopped (drivers §4.5).
    // The launcher's alone.
    if (n == 8 && !memcmp(text, "shutdown", 8)) {
        if (nodetree_session_grant(nodetree_caller(devmgr.tree)))
            return NODE_ERROR_DENIED;
        drivers_shutdown();
        return NODE_OK;
    }
    // Opening the file is no authority: every `use devmgr` can. What commands a
    // driver, and the grants below, is the holder's or a granted word's.
    const struct nodetree_session *who = nodetree_caller(devmgr.tree);
    bool commands = !nodetree_session_grant(who) || nodeserve_has_word(&devmgr.serve, who, "ctl");
    if (!commands)
        return NODE_ERROR_DENIED;
    if (n > 8 && n - 8 < sizeof name && !memcmp(text, "restart ", 8)) {
        size_t length = text[n - 1] == '\n' ? n - 9 : n - 8;
        memcpy(name, text + 8, length);
        name[length] = 0;
        return drivers_restart(name) ? NODE_OK : NODE_ERROR_NOT_FOUND;
    }
#if VX_DEBUG
    if (n > 7 && n - 7 < sizeof name && !memcmp(text, "unplug ", 7)) {
        size_t length = text[n - 1] == '\n' ? n - 8 : n - 7;
        memcpy(name, text + 7, length);
        name[length] = 0;
        return drivers_unplug(name) ? NODE_OK : NODE_ERROR_NOT_FOUND;
    }
    if (n > 5 && n - 5 < sizeof name && !memcmp(text, "kill ", 5)) {
        size_t length = text[n - 1] == '\n' ? n - 6 : n - 5;
        memcpy(name, text + 5, length);
        name[length] = 0;
        return drivers_kill(name) ? NODE_OK : NODE_ERROR_NOT_FOUND;
    }
    bool hang = n > 5 && !memcmp(text, "hang ", 5), stall = n > 6 && !memcmp(text, "stall ", 6),
         stray = n > 6 && !memcmp(text, "stray ", 6), refuse = n > 7 && !memcmp(text, "refuse ", 7);
    size_t skip = hang ? 5 : refuse ? 7 : 6;
    if ((hang || stall || stray || refuse) && n - skip < sizeof name) {
        size_t length = text[n - 1] == '\n' ? n - skip - 1 : n - skip;
        memcpy(name, text + skip, length);
        name[length] = 0;
        return drivers_fault(name, hang    ? DRV_HANG
                                   : stall ? DRV_STALL
                                   : stray ? DRV_STRAY
                                           : DRV_REFUSE)
                   ? NODE_OK
                   : NODE_ERROR_NOT_FOUND;
    }
#endif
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

#if VX_DEBUG
static void die(struct dispatch_timer *t)
{
    (void)t;
    vx_exits(1, "devmgr: told to die");
}

static void stray_all(struct dispatch_timer *t)
{
    (void)t;
    vx_print("devmgr: told to stray: each driver's next DMA is refused");
    drivers_stray_all();
}
#endif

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
    if (!acpi_fault())
        vx_print("vx-check: devmgr.acpi %s",
                 devmgr.machine.windows_known && acpi_devices(&devmgr.machine) ? "pass" : "fail");
#if VX_DEBUG
    vx_print("vx-check: trace.clock %s", trace_clock_check(devmgr.machine.lease) ? "pass" : "fail");
#endif

    devmgr.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!devmgr.tree)
        vx_exits(2, "devmgr: no memory");
    struct treenode *root = nodetree_root(devmgr.tree);
    if (!nodetree_add_text(root, "status", status, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr) ||
        !nodetree_add_text(root, "acpi", acpi_text, nullptr, nullptr))
        vx_exits(2, "devmgr: no memory");
    if (dispatch_init(&devmgr.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&devmgr.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                  .endpoint = endpoint,
                                                                  .tree = devmgr.tree,
                                                                  .dispatcher = &devmgr.loop}) !=
            VX_OK)
        vx_exits(2, "devmgr: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
#if VX_DEBUG
        // A board's provoked DMA fault (M06 exit), once the session is up.
        if (!strcmp(vx_arg(i), "stray")) {
            static struct dispatch_timer astray;
            dispatch_timer_arm(&devmgr.loop, &astray, devmgr_now() + UINT64_C(30000000000), 0,
                               stray_all);
            continue;
        }
        // The boot scenario of its own death: once its drivers have started.
        if (!strcmp(vx_arg(i), "die")) {
            static struct dispatch_timer death;
            dispatch_timer_arm(&devmgr.loop, &death, devmgr_now() + UINT64_C(3000000000), 0, die);
            continue;
        }
#endif
        if (!strcmp(vx_arg(i), "disks-dry")) {
            drivers_dry_disks();
            continue;
        }
        if (strncmp(vx_arg(i), "rsdp ", 5) && strncmp(vx_arg(i), "acpid-", 6) &&
            nodeserve_command(&devmgr.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("devmgr: refused '%s'", vx_arg(i));
    }
    if (!drivers_start(&devmgr.machine, &devmgr.loop, devmgr.tree))
        vx_print("devmgr: no drivers can be started");
    dispatch_run(&devmgr.loop);
    vx_exits(3, "devmgr: the loop ended");
}
