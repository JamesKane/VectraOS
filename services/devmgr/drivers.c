// SPDX-License-Identifier: BSD-2-Clause
// Binding (drivers §4.2, §4.3): the records, who drives what, and the instances.
// The restart policy is the supervision library's; the order an instance is made
// and ended in is <devrec/instance.h>'s; here are the calls.
#include <drv/drv.h>
#include "devmgr.h"
#include <devrec/instance.h>
#include <launch/launch.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <super/super.h>

#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define RECORD_BYTES 1024
#define DRIVER_BUDGET 1536 // pages: six drivers within devmgr's own 48 MiB
// What the launcher lets a service reach: a record may ask for less.
#define DRIVER_MAX_PRIORITY 8
#define DRIVER_PRIORITY 6

struct bound {
    struct devrec_instance instance;
    struct devrec_effects effects;
    struct machine *machine;
    size_t function;
    const struct devrec *record;
    struct devrec_grant grant;
    struct handle lease, window[DEVREC_WINDOWS_MAX], line, stream, endpoint, domain, status;
    struct handle port, ready_word; // the class's endpoint, and the driver's word
    int unit, watching;
    uint64_t behind;       // the number of the IOMMU unit in front of it
    unsigned ordinal;      // of its class, in bus-path order
    struct treenode *node; // dev/<class>/<name>, while the device is ready
    // The driver's health: a ping each period, and how many went unanswered.
    struct handle ping;
    struct dispatch_timer beat, stopping;
    bool ready, ponged;
    unsigned missed;
    uint64_t connections;
};

static struct {
    char text[RECORDS_MAX][RECORD_BYTES], scratch[RECORDS_MAX][RECORD_BYTES + 1];
    struct devrec record[RECORDS_MAX];
    size_t records;
    struct bound bound[BOUND_MAX];
    unsigned count;
    struct super super;
    struct handle deaths;
    struct dispatcher *loop;
    struct dispatch_timer timer;
    struct ns *ns;
    struct vx_images images;
    struct nodetree *tree;
    bool stopped; // ordered shutdown has begun (§4.5): nothing is bound again
    bool dry_disks;
    struct machine *machine;
} drivers;

// ---- the tree (§3.8) ----

#define EVENTS 64

// The last events, each with its generation: what was added, bound, failed or
// removed.
static struct {
    uint64_t generation;
    struct {
        const char *what, *cls;
        unsigned ordinal;
    } at[EVENTS];
} events;

static void happened(const struct bound *b, const char *what)
{
    unsigned i = events.generation++ % EVENTS;
    events.at[i].what = what;
    events.at[i].cls = b->record->cls;
    events.at[i].ordinal = b->ordinal;
}

static void events_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    uint64_t first = events.generation > EVENTS ? events.generation - EVENTS : 0;
    for (uint64_t g = first; g < events.generation; g++)
        nodetree_printf(out, "%llu %s %s%u\n", (unsigned long long)(g + 1),
                        events.at[g % EVENTS].what, events.at[g % EVENTS].cls,
                        events.at[g % EVENTS].ordinal);
}

// Devices whose DMA nothing confines.
static void trust_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    for (unsigned i = 0; i < drivers.count; i++) {
        const struct bound *b = &drivers.bound[i];
        if (b->instance.stream && !b->instance.confined)
            nodetree_printf(out, "%s%u unconfined\n", b->record->cls, b->ordinal);
    }
}

// What confines each device's DMA: the unit, by the kernel's number for it.
// ctx: a class, for the class's own file; null for all.
static void dma_text(void *ctx, struct nodetree_text *out)
{
    const char *cls = ctx;
    for (unsigned i = 0; i < drivers.count; i++) {
        const struct bound *b = &drivers.bound[i];
        if (!b->instance.stream || (cls && strcmp(b->record->cls, cls)))
            continue;
        if (b->instance.confined)
            nodetree_printf(out, "%s%u confined-by=iommu%llu\n", b->record->cls, b->ordinal,
                            (unsigned long long)b->behind);
        else
            nodetree_printf(out, "%s%u unconfined\n", b->record->cls, b->ordinal);
    }
}

// A connection to the class's sessions: a badge of the instance's endpoint, so
// that it ends with the instance.
static enum vx_status connect(void *ctx, uint32_t rights, uint64_t ticket, struct handle *out)
{
    (void)rights;
    (void)ticket;
    struct bound *b = ctx;
    return b->port.value ? vx_badge_create(b->port, ++b->connections, out) : VX_REVOKED;
}

// ---- health (§3.7, §4.3) ----

#define BEAT_NS UINT64_C(2000000000)
#define BEATS_MISSED 3 // a driver silent this long is ended
#define BEATS_PROBE 5  // and one that is not ready in this
#define STOP_NS UINT64_C(2000000000)

static void drain(void);

static struct bound *bound_of(struct dispatch_timer *t, size_t at)
{
    return (struct bound *)(void *)((uint8_t *)t - at);
}

static void beat(struct dispatch_timer *t)
{
    struct bound *b = bound_of(t, offsetof(struct bound, beat));
    b->missed = b->ready && b->ponged ? 0 : b->missed + 1;
    b->ponged = false;
    if (b->missed >= (b->ready ? BEATS_MISSED : BEATS_PROBE)) {
        vx_print("devmgr: %s is silent: ended", b->record->name);
        (void)super_command(&drivers.super, devmgr_now(), (int)(b - drivers.bound), SUPER_CMD_KILL);
        drain();
        return;
    }
    if (b->ready)
        (void)vx_signal_raise(b->ping, DRV_PING);
    dispatch_timer_arm(drivers.loop, t, devmgr_now() + BEAT_NS, BEAT_NS / 4, beat);
}

// It has been asked to stop and has, or its time is up.
static void restart_now(struct bound *b)
{
    dispatch_timer_cancel(drivers.loop, &b->stopping);
    (void)super_command(&drivers.super, devmgr_now(), (int)(b - drivers.bound), SUPER_CMD_RESTART);
    drain();
}

static void stop_overdue(struct dispatch_timer *t)
{
    struct bound *b = bound_of(t, offsetof(struct bound, stopping));
    vx_print("devmgr: %s did not stop: ended", b->record->name);
    restart_now(b);
}

static void ready(void *ctx, uint64_t bits)
{
    struct bound *b = ctx;
    if (bits & DRV_PONG)
        b->ponged = true;
    if (bits & DRV_STOPPED && b->stopping.armed) {
        restart_now(b);
        return;
    }
    if (!(bits & DRV_READY) || b->node)
        return;
    b->ready = b->ponged = true;
    b->missed = 0;
    struct treenode *dev = nodetree_at(drivers.tree, "/dev");
    static char path[64], name[48];
    vx_snprintf(path, sizeof path, "/dev/%s", b->record->cls);
    struct treenode *dir = nodetree_at(drivers.tree, path);
    if (!dir)
        dir = nodetree_add_dir(dev, b->record->cls);
    vx_snprintf(name, sizeof name, "%s%u", b->record->cls, b->ordinal);
    if (dir)
        b->node = nodetree_add_service(dir, name, connect, b);
    happened(b, "bound");
}

// ---- a dying kernel (kernel §3.7) ----

// Bus mastering off, which a panic does so that a device a driver was given
// writes nothing into the next boot's memory. The window on the function's
// config space is kept for as long as the function is bound: the set goes with
// it.
static void quiesce_at_panic(struct machine *m, const struct pci_function *f)
{
    const struct segment *s = segment_of(m, f->segment);
    static const struct vx_quiesce_op off = {
        .kind = 2, .width = 2, .offset = 4, .value = 0, .mask = 4}; // command: bus master
    struct handle window = {};
    enum vx_status status = vx_window_create(m->lease, s->base + ((uint64_t)pci_bdf(f) << 12),
                                             VX_PAGE_SIZE, 1, &window);
    if (status == VX_OK)
        status = vx_quiesce_register(window, &off, 1);
    if (status != VX_OK)
        vx_print("devmgr: no quiesce at panic for %u: %d", pci_bdf(f), status);
}

// ---- the records ----

static void record_add(void *ctx, const char *name, enum node_kind kind)
{
    (void)ctx;
    (void)kind;
    static char path[NS_PATH_MAX];
    size_t n = drivers.records, got = 0;
    if (n == RECORDS_MAX || vx_snprintf(path, sizeof path, "/boot/drivers/%s", name) >= sizeof path)
        return;
    if (ns_read_file(drivers.ns, path, drivers.text[n], RECORD_BYTES, &got) != 0 ||
        got == RECORD_BYTES) {
        vx_print("devmgr: record %s cannot be read", name);
        return;
    }
    struct devrec_error error;
    if (!devrec_parse(&drivers.record[n], drivers.text[n], got, drivers.scratch[n], &error)) {
        vx_print("devmgr: record %s:%u: %s", name, error.line, error.why);
        return;
    }
    drivers.records++;
    if (devrec_clash(drivers.record, drivers.records) >= 0) {
        vx_print("devmgr: record %s shares a rule with another", name);
        drivers.records--;
    }
}

// ---- the effects ----

static const struct pci_function *function_of(const struct bound *b)
{
    return &b->machine->function[b->function];
}

static const struct pci_ops *config_of(const struct bound *b)
{
    return &segment_of(b->machine, function_of(b)->segment)->ops;
}

static bool grant_of(struct bound *b)
{
    struct machine *m = b->machine;
    const struct pci_function *f = function_of(b);
    const struct segment *s = segment_of(m, f->segment);
    static struct vx_range ecam[SEGMENTS_MAX];
    for (unsigned i = 0; i < m->segments; i++) {
        const struct segment *e = &m->segment[i];
        ecam[i] = (struct vx_range){e->base + e->first * BUS_BYTES,
                                    (uint64_t)(e->last - e->first + 1) * BUS_BYTES};
    }
    const struct devrec_bus bus = {m->function, m->functions, ecam,    m->segments,
                                   PAGE,        m->left_out,  m->host, m->hosts};
    uint64_t config = s->base + (uint64_t)pci_bdf(f) * PAGE;
    return devrec_grant(&bus, b->function, config, 1, &b->grant);
}

static enum vx_status make_lease(void *ctx)
{
    struct bound *b = ctx;
    if (!grant_of(b))
        return VX_UNSUPPORTED;
    struct vx_range range[DEVREC_WINDOWS_MAX];
    for (unsigned i = 0; i < b->grant.windows; i++)
        range[i] = (struct vx_range){b->grant.window[i].base, b->grant.window[i].length};
    const struct vx_lease_spec spec = {.mmio = (uint64_t)(uintptr_t)range,
                                       .mmio_count = b->grant.windows,
                                       .identities = (uint64_t)(uintptr_t)&b->grant.identity,
                                       .identity_count = 1,
                                       .vectors = b->grant.vectors};
    return vx_lease_derive(b->machine->lease, &spec, &b->lease);
}

static enum vx_status make_windows(void *ctx)
{
    struct bound *b = ctx;
    enum vx_status status = VX_OK;
    for (unsigned i = 0; status == VX_OK && i < b->grant.windows; i++)
        status = vx_window_create(b->lease, b->grant.window[i].base, b->grant.window[i].length, 1,
                                  &b->window[i]);
    return status;
}

static void stream_end(void *ctx)
{
    struct bound *b = ctx;
    (void)vx_destroy(b->stream);
    vx_close(&b->stream);
}

// From the lease on all hardware: it outlives the instance's (drivers §3.4).
static enum vx_status make_stream(void *ctx, bool *confined)
{
    struct bound *b = ctx;
    enum vx_status status = vx_stream_create(b->machine->lease, &b->grant.identity, &b->stream);
    struct vx_info_result info = {};
    if (status == VX_OK) {
        status = vx_info(b->stream, &info);
        if (status != VX_OK)
            stream_end(b); // nothing is attached to it yet
    }
    *confined = info.a & 1;
    b->behind = info.b;
    return status;
}

static void decode(const struct bound *b)
{
    const struct pci_ops *ops = config_of(b);
    for (uint32_t i = function_of(b)->parent; i != PCI_NONE; i = b->machine->function[i].parent)
        pci_decode(ops, &b->machine->function[i]);
    pci_decode(ops, function_of(b));
}

static enum vx_status make_vectors(void *ctx)
{
    struct bound *b = ctx;
    const struct pci_function *f = function_of(b);
    if (!b->grant.vectors)
        return VX_UNSUPPORTED; // nothing here drives a wired line yet
    struct vx_vector vector[DEVREC_VECTORS_MAX];
    enum vx_status status = vx_line_message(b->lease, b->grant.identity.requester, true,
                                            b->grant.vectors, vector, &b->line);
    if (status != VX_OK)
        return status;
    uint64_t base = b->grant.table_address & ~(PAGE - 1);
    uint64_t end = (b->grant.table_address + 16u * f->msix_count + PAGE - 1) & ~(PAGE - 1);
    // Decoding first, mastering not yet: a function or bridge that firmware left
    // off would lose the writes.
    decode(b);
    struct mapping table;
    if (!map_range(b->machine->lease, base, end - base, 1, VX_MAP_READ | VX_MAP_WRITE, &table))
        return VX_NO_MEMORY;
    volatile uint32_t *entry =
        (volatile uint32_t *)(uintptr_t)(table.at + (b->grant.table_address - base));
    for (uint32_t i = 0; i < f->msix_count; i++) {
        bool used = i < b->grant.vectors;
        entry[4 * i + 0] = used ? (uint32_t)vector[i].address : 0;
        entry[4 * i + 1] = used ? (uint32_t)(vector[i].address >> 32) : 0;
        entry[4 * i + 2] = used ? vector[i].data : 0;
        entry[4 * i + 3] = used ? 0 : 1; // the rest stay masked
    }
    unmap_range(&table);
    return VX_OK;
}

// The function and the bridges above it may master the bus; MSI-X is on.
static void enable(struct bound *b)
{
    const struct pci_function *f = function_of(b);
    const struct pci_ops *ops = config_of(b);
    for (uint32_t i = f->parent; i != PCI_NONE; i = b->machine->function[i].parent)
        pci_enable(ops, &b->machine->function[i]);
    pci_enable(ops, f);
    uint32_t control = ops->read(ops->ctx, pci_bdf(f), f->msix + 2u, 2);
    ops->write(ops->ctx, pci_bdf(f), f->msix + 2u, 2, (control & ~0x4000u) | 0x8000u);
}

static enum vx_status launch(void *ctx)
{
    struct bound *b = ctx;
    static char path[NS_PATH_MAX];
    static char names[VX_LAUNCH_GRANTS][48];
    static const char *name_of[VX_LAUNCH_GRANTS];
    struct vx_grant_spec grant[VX_LAUNCH_GRANTS];
    unsigned n = 0;
    for (unsigned i = 0; i < b->grant.windows && n < VX_LAUNCH_GRANTS - 6; i++) {
        const struct devrec_window *w = &b->grant.window[i];
        vx_snprintf(names[n], sizeof names[n], "mmio %s %u %llu", w->name, w->index,
                    (unsigned long long)w->length);
        grant[n++] = (struct vx_grant_spec){VX_START_DEVICE, b->window[i],
                                            VX_R_INSPECT | VX_R_WINDOW_MAP_READ |
                                                (w->read_only ? 0 : VX_R_WINDOW_MAP_WRITE)};
    }
    vx_snprintf(names[n], sizeof names[n], "irq vec 0 %u", b->grant.vectors);
    grant[n++] = (struct vx_grant_spec){VX_START_DEVICE, b->line, VX_R_INSPECT | VX_R_MANAGE};
    vx_snprintf(names[n], sizeof names[n], "stream dma 0 0");
    grant[n++] = (struct vx_grant_spec){VX_START_DEVICE, b->stream, VX_R_INSPECT | VX_R_MANAGE};
    // The class's endpoint and the word that it is ready, new for this instance.
    if (vx_endpoint_create(&b->port) != VX_OK || vx_signal_create(&b->ready_word) != VX_OK)
        return VX_NO_MEMORY;
    vx_snprintf(names[n], sizeof names[n], "port class 0 0");
    grant[n++] =
        (struct vx_grant_spec){VX_START_DEVICE, b->port, VX_R_INSPECT | VX_R_ENDPOINT_REPLY};
    vx_snprintf(names[n], sizeof names[n], "ready signal 0 0");
    grant[n++] =
        (struct vx_grant_spec){VX_START_DEVICE, b->ready_word, VX_R_INSPECT | VX_R_SIGNAL_RAISE};
    if (vx_signal_create(&b->ping) != VX_OK)
        return VX_NO_MEMORY;
    vx_snprintf(names[n], sizeof names[n], "ping signal 0 0");
    grant[n++] = (struct vx_grant_spec){VX_START_DEVICE, b->ping, VX_R_INSPECT | VX_R_SIGNAL_WAIT};
    b->watching =
        dispatch_signal(drivers.loop, b->ready_word, DRV_READY | DRV_PONG | DRV_STOPPED, ready, b);
    if (b->watching < 0)
        return VX_LIMIT;
    b->ready = b->ponged = false;
    b->missed = 0;
    dispatch_timer_arm(drivers.loop, &b->beat, devmgr_now() + BEAT_NS, BEAT_NS / 4, beat);
    // A disk's driver is told what booted, and with it what it may write.
    bool block = !strcmp(b->record->cls, "block");
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    if (block && facts.value) {
        vx_snprintf(names[n], sizeof names[n], "bootdata");
        grant[n++] =
            (struct vx_grant_spec){VX_START_BOOT_FACTS, facts, VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }
    for (unsigned i = 0; i < n; i++)
        name_of[i] = names[i];

    vx_snprintf(path, sizeof path, "/bin/%s", b->record->name);
    if (!vx_images_find(&drivers.images, path + 1) &&
        vx_images_from_ns(&drivers.images, vx_self(), drivers.ns, path) != 0)
        return VX_INVALID;
    enum vx_status status = vx_endpoint_create(&b->endpoint);
    if (status != VX_OK)
        return status;
    enable(b);
    if (devrec_ordered(b->machine->oem, b->machine->oem_table, function_of(b)))
        pci_ordered(config_of(b), function_of(b));
    static const char *const dry[] = {"dry"};
    uint32_t priority = b->record->priority ? b->record->priority : DRIVER_PRIORITY;
    priority = priority > DRIVER_MAX_PRIORITY ? DRIVER_MAX_PRIORITY : priority;
    const struct vx_program program = {.image = path + 1,
                                       .name = b->record->name,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = DRIVER_MAX_PRIORITY,
                                       .priority = priority,
                                       .budget_pages = DRIVER_BUDGET,
                                       .grants = grant,
                                       .grant_count = n,
                                       .grant_names = name_of,
                                       .export = b->endpoint,
                                       .args = block && drivers.dry_disks ? dry : nullptr,
                                       .arg_count = block && drivers.dry_disks ? 1 : 0,
                                       .images = &drivers.images,
                                       .status = &b->status};
    const char *why = "";
    status = vx_launch(vx_self(), &program, &b->domain, &why);
    if (status == VX_OK)
        status = vx_domain_watch(b->domain, drivers.deaths, (uint64_t)(b - drivers.bound) + 1);
    if (status != VX_OK)
        vx_print("devmgr: %s: %s: %d", b->record->name, why, status);
    return status;
}

static void sever(void *ctx)
{
    struct bound *b = ctx;
    // Dead already, but for a launch that could not be watched.
    if (b->domain.value)
        (void)vx_domain_kill(b->domain, 1);
    if (b->lease.value)
        (void)vx_lease_end(b->lease, true);
    for (unsigned i = 0; i < DEVREC_WINDOWS_MAX; i++)
        if (b->window[i].value)
            vx_close(&b->window[i]);
    // The name goes with the instance; its connections with its endpoint.
    if (b->node) {
        nodetree_remove(b->node);
        b->node = nullptr;
    }
    dispatch_timer_cancel(drivers.loop, &b->beat);
    dispatch_timer_cancel(drivers.loop, &b->stopping);
    b->ready = false;
    if (b->watching >= 0) {
        dispatch_remove(drivers.loop, b->watching);
        b->watching = -1;
    }
    struct handle *const rest[] = {&b->line,   &b->lease, &b->endpoint,   &b->domain,
                                   &b->status, &b->port,  &b->ready_word, &b->ping};
    for (unsigned i = 0; i < sizeof rest / sizeof *rest; i++)
        if (rest[i]->value)
            vx_close(rest[i]);
}

static enum pci_stopped stop(void *ctx)
{
    struct bound *b = ctx;
    return pci_function_stop(config_of(b), function_of(b));
}

// ---- supervision ----

static void tick(struct dispatch_timer *t);

static void drain(void)
{
    struct super_action a;
    while (super_next(&drivers.super, &a)) {
        struct bound *b = a.unit >= 0 ? &drivers.bound[a.unit] : nullptr;
        switch (a.kind) {
        case SUPER_ACT_START: {
            if (drivers.stopped)
                break;
            enum vx_status status = devrec_start(&b->instance);
            if (status != VX_OK)
                vx_print("devmgr: %s does not start: %d", b->record->name, status);
            super_started(&drivers.super, devmgr_now(), a.unit, a.instance,
                          status == VX_OK ? SUPER_START_OK : SUPER_START_FAILED);
            break;
        }
        case SUPER_ACT_KILL:
            if (b->domain.value)
                (void)vx_domain_kill(b->domain, a.code);
            break;
        case SUPER_ACT_RELEASE:
            devrec_end(&b->instance);
            break;
        case SUPER_ACT_LOG:
            if (b)
                vx_print("devmgr: %s: log %d, code %llu", b->record->name, a.log,
                         (unsigned long long)a.code);
            break;
        default:
            break;
        }
    }
    uint64_t next = super_next_deadline(&drivers.super);
    if (next != SUPER_NEVER)
        dispatch_timer_arm(drivers.loop, &drivers.timer, next, 0, tick);
}

static void tick(struct dispatch_timer *t)
{
    (void)t;
    super_tick(&drivers.super, devmgr_now());
    drain();
}

static void died(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    VX_INCOMING(in);
    while (vx_recv(drivers.deaths, &in, 1, 0) == VX_OK) {
        uint64_t i = in.cookie - 1;
        if (i >= drivers.count || !drivers.bound[i].domain.value)
            continue;
        struct vx_domain_status s = {};
        if (vx_domain_info(drivers.bound[i].domain, &s) != VX_OK)
            continue;
        const struct super_unit *u = &drivers.super.unit[i];
        vx_print("devmgr: %s ended, code %llu", drivers.bound[i].record->name,
                 (unsigned long long)s.code);
        // A driver that says it cannot drive this device is not started again.
        if (s.cause == VX_CAUSE_EXIT && s.code == 3)
            (void)super_command(&drivers.super, devmgr_now(), (int)i, SUPER_CMD_END);
        super_ended(&drivers.super, devmgr_now(), (int)i, u->instance, s.code,
                    s.cause == VX_CAUSE_EXIT ? SUPER_EXIT : SUPER_FAULT);
        drain();
        if (u->state == SUPER_FAILED)
            happened(&drivers.bound[i], "failed");
    }
}

void drivers_describe(size_t i, char *out, size_t size)
{
    out[0] = 0;
    for (unsigned k = 0; k < drivers.count; k++) {
        const struct bound *b = &drivers.bound[k];
        if (b->function != i)
            continue;
        vx_snprintf(out, size, " service=%s state=%s dma=%s", b->record->name,
                    super_state_name(drivers.super.unit[k].state),
                    !b->instance.stream    ? "-"
                    : b->instance.confined ? "confined"
                                           : "unconfined");
    }
}

static struct bound *named(const char *name)
{
    for (unsigned i = 0; i < drivers.count; i++) {
        struct bound *b = &drivers.bound[i];
        char full[48];
        vx_snprintf(full, sizeof full, "%s%u", b->record->cls, b->ordinal);
        if (!strcmp(full, name))
            return b;
    }
    return nullptr;
}

// A ready driver is asked to stop first, and restarted when it has or when its
// time is up (§4.3).
bool drivers_restart(const char *name)
{
    struct bound *b = named(name);
    if (!b || drivers.stopped)
        return false;
    if (b->ready && !b->stopping.armed) {
        dispatch_timer_arm(drivers.loop, &b->stopping, devmgr_now() + STOP_NS, 0, stop_overdue);
        (void)vx_signal_raise(b->ping, DRV_QUIESCE);
        return true;
    }
    bool did = super_command(&drivers.super, devmgr_now(), (int)(b - drivers.bound),
                             SUPER_CMD_RESTART) == SUPER_OK;
    drain();
    return did;
}

// §4.5 step 3, for the functions no driver was given too.
static void sweep(struct machine *m)
{
    size_t swept = 0;
    for (unsigned k = 0; k < m->segments; k++) {
        const struct segment *s = &m->segment[k];
        // Once a segment: its ops reach every allocation of it.
        if (segment_of(m, s->number) != s)
            continue;
        if (!pci_sweep(&s->ops, s->number, m->function, m->functions, &swept))
            continue;
        for (size_t i = 0; i < m->functions; i++) {
            const struct pci_function *f = &m->function[i];
            if (f->segment == s->number && pci_sweepable(f) && pci_pending(&s->ops, f))
                vx_print("devmgr: %04x:%02x:%02x.%u may still write", f->segment, f->bus, f->device,
                         f->function);
        }
    }
    vx_print("devmgr: bus mastering off on %zu functions", swept);
}

// Ordered shutdown (§4.5): stop binding, ask every driver to quiesce at once,
// 2 s shared, then end them, which turns off their devices' bus mastering and
// lets go of their streams, then the sweep. There are no providers to stop after
// them (a record that needs one is not bound), and resetting platform devices and
// cutting power are a board's (M6).
void drivers_shutdown(void)
{
    uint64_t until = devmgr_now() + STOP_NS;
    drivers.stopped = true; // nothing is bound or started again
    for (unsigned i = 0; i < drivers.count; i++) {
        struct bound *b = &drivers.bound[i];
        dispatch_timer_cancel(drivers.loop, &b->beat);
        dispatch_timer_cancel(drivers.loop, &b->stopping);
        if (b->ready)
            (void)vx_signal_raise(b->ping, DRV_QUIESCE);
    }
    for (unsigned i = 0; i < drivers.count; i++) {
        struct bound *b = &drivers.bound[i];
        uint64_t bits = 0;
        while (b->ready && !(bits & DRV_STOPPED)) {
            if (vx_signal_wait(b->ready_word, DRV_STOPPED, until, 0, &bits) != VX_OK) {
                vx_print("devmgr: %s did not stop", b->record->name);
                break;
            }
        }
        // A driver that stopped reset its device: it holds no address.
        bool stopped = bits & DRV_STOPPED;
        (void)super_command(&drivers.super, devmgr_now(), (int)i, SUPER_CMD_END);
        struct handle domain = {};
        if (b->domain.value && vx_duplicate(b->domain, VX_R_INSPECT, &domain) != VX_OK)
            domain = (struct handle){};
        drain(); // kills it
        if (domain.value) {
            struct vx_domain_status s;
            (void)vx_wait_dead(domain, devmgr_now() + STOP_NS / 2, &s);
            vx_close(&domain);
        }
        if (b->instance.made) {
            b->instance.quiesced = stopped;
            super_ended(&drivers.super, devmgr_now(), (int)i, drivers.super.unit[i].instance, 0,
                        SUPER_EXIT);
            drain(); // severs it, stops the function, ends the stream
        }
        if (b->instance.stream)
            vx_print("devmgr: %s may still write", b->record->name);
    }
    sweep(drivers.machine);
    vx_print("devmgr: drivers stopped");
}

#if VX_DEBUG
// Ended at once, as a fault would end it: not asked to stop.
bool drivers_kill(const char *name)
{
    struct bound *b = named(name);
    if (!b)
        return false;
    bool did = super_command(&drivers.super, devmgr_now(), (int)(b - drivers.bound),
                             SUPER_CMD_KILL) == SUPER_OK;
    drain();
    return did;
}

// As a bus that reports removal would: no bus here does (§4.4).
bool drivers_unplug(const char *name)
{
    struct bound *b = named(name);
    if (!b)
        return false;
    devrec_remove(&b->instance, false);
    (void)super_command(&drivers.super, devmgr_now(), (int)(b - drivers.bound), SUPER_CMD_END);
    drain();
    happened(b, "removed");
    return true;
}

void drivers_stray_all(void)
{
    for (unsigned i = 0; i < drivers.count; i++)
        if (drivers.bound[i].ready)
            (void)vx_signal_raise(drivers.bound[i].ping, DRV_STRAY);
}

bool drivers_fault(const char *name, uint64_t bit)
{
    const struct bound *b = named(name);
    return b && b->ready && vx_signal_raise(b->ping, bit) == VX_OK;
}
#endif

void drivers_dry_disks(void)
{
    drivers.dry_disks = true;
}

// A class's directory and its dma file, made before any device is ready, so
// that a mount of the one class can be (M07-1 §3.4).
static bool class_dir(struct nodetree *tree, const char *cls)
{
    struct treenode *dir = nodetree_add_dir(nodetree_at(tree, "/dev"), cls);
    return dir && nodetree_add_text(dir, "dma", dma_text, nullptr, (void *)(uintptr_t)cls);
}

bool drivers_start(struct machine *m, struct dispatcher *loop, struct nodetree *tree)
{
    drivers.machine = m;
    drivers.loop = loop;
    drivers.tree = tree;
    struct treenode *root = nodetree_root(tree);
    if (!nodetree_add_dir(root, "dev") ||
        !nodetree_add_text(root, "events", events_text, nullptr, nullptr) ||
        !nodetree_add_text(root, "trust", trust_text, nullptr, nullptr) ||
        // In dev/, which is all a client of the devices has.
        !nodetree_add_text(nodetree_at(tree, "/dev"), "dma", dma_text, nullptr, nullptr) ||
        !class_dir(tree, "block") || !class_dir(tree, "net"))
        return false;
    drivers.ns = devmgr_ns();
    if (!drivers.ns || vx_endpoint_create(&drivers.deaths) != VX_OK ||
        dispatch_add(loop, drivers.deaths, 1, died, nullptr) < 0)
        return false;
    if (ns_list(drivers.ns, "/boot/drivers", record_add, nullptr) != 0)
        vx_print("devmgr: no driver records");
    super_init(&drivers.super);
    for (size_t i = 0; i < m->functions && drivers.count < BOUND_MAX; i++) {
        struct devrec_match match = devrec_match(drivers.record, drivers.records, &m->function[i]);
        if (match.kind == DEVREC_AMBIGUOUS)
            vx_print("devmgr: %s and %s both claim a device", drivers.record[match.record].name,
                     drivers.record[match.other].name);
        if (match.kind != DEVREC_BOUND)
            continue;
        struct bound *b = &drivers.bound[drivers.count];
        *b = (struct bound){
            .machine = m, .function = i, .record = &drivers.record[match.record], .watching = -1};
        for (unsigned k = 0; k < drivers.count; k++)
            b->ordinal += !strcmp(drivers.bound[k].record->cls, b->record->cls);
        quiesce_at_panic(m, &m->function[i]);
        b->effects = (struct devrec_effects){make_lease,   make_windows, make_stream,
                                             make_vectors, launch,       sever,
                                             stop,         stream_end,   b};
        b->instance.effects = &b->effects;
        b->instance.stop_first = !strcmp(b->record->cls, "block");
        b->unit = super_add(&drivers.super,
                            &(struct super_unit_config){.restart = SUPER_RESTART_ON_FAILURE});
        if (b->unit == (int)drivers.count)
            drivers.count++;
        else
            continue;
        happened(b, "added");
    }
    super_boot(&drivers.super, devmgr_now());
    drain();
    return true;
}
