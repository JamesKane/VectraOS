// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <kernel/log.h>

#include "its.h"

enum : uint32_t {
    GITS_CTLR = 0x0,
    GITS_TYPER = 0x8,
    GITS_CBASER = 0x80,
    GITS_CWRITER = 0x88,
    GITS_CREADR = 0x90,
    GITS_BASER = 0x100,
    GITS_TRANSLATER = 0x10040,
    GICR_CTLR = 0x0,
    GICR_TYPER = 0x8,
    GICR_PROPBASER = 0x70,
    GICR_PENDBASER = 0x78,
};

#define VALID (UINT64_C(1) << 63)
// Every table non-cacheable and cleaned after writing: right whether or not the
// ITS looks in the caches.
#define CACHE_NC_BASER (UINT64_C(1) << 59)
#define CACHE_NC_GICR (UINT64_C(1) << 7)
#define PTZ (UINT64_C(1) << 62)
#define ADDRESS_51_12 UINT64_C(0x000ffffffffff000)

#define CMD_MOVI 0x01
#define CMD_INT 0x03
#define CMD_SYNC 0x05
#define CMD_MAPD 0x08
#define CMD_MAPC 0x09
#define CMD_MAPTI 0x0a
#define CMD_INV 0x0c
#define CMD_DISCARD 0x0f

#define ID_BITS 14 // LPIs from 8192 to 16383
#define EVENT_BITS 6
#define DEVICES 32
#define LPI_ON 0x83 // priority 0x80, group 1, enabled
#define POLL_NS UINT64_C(10000000)

static struct lock its_lock = LOCK_INIT(RANK_IOMMU); // under the lines lock
static volatile uint8_t *regs;
static uint64_t its_phys, gicr_phys;
static const volatile uint8_t *gicr_base;
static const struct iort *table;
static bool up, dead;
static bool physical_target; // TYPER.PTA
static uint32_t device_ids;  // how many the device table holds
static uint64_t queue, config, pending[VX_CORES_MAX];
static bool clearable[VX_CORES_MAX]; // LPIs went off again when tried
static uint32_t write_at;
static volatile uint8_t *redistributor[VX_CORES_MAX]; // with LPIs on
static uint64_t target[VX_CORES_MAX]; // each core's redistributor, as commands name it
static bool reachable[VX_CORES_MAX];

static struct device {
    uint32_t id;
    uint64_t itt, events; // taken
} devices[DEVICES];
static uint32_t n_devices;

static struct message {
    bool open;
    uint8_t device, event, core;
} messages[MSI_SLOTS];

static uint32_t rd32(uint32_t at)
{
    return *(volatile uint32_t *)(regs + at);
}

static uint64_t rd64(uint32_t at)
{
    return *(volatile uint64_t *)(regs + at);
}

static void wr32(uint32_t at, uint32_t value)
{
    *(volatile uint32_t *)(regs + at) = value;
}

static void wr64(uint32_t at, uint64_t value)
{
    *(volatile uint64_t *)(regs + at) = value;
}

static void clean(uint64_t pa, size_t bytes)
{
    for (size_t at = 0; at < bytes; at += PAGE_SIZE)
        machine_cache_flush(pa + at);
    machine_dma_barrier();
}

// Zeroed, and known so in memory.
static uint64_t table_frames(size_t bytes)
{
    unsigned order = 0;
    while (((size_t)PAGE_SIZE << order) < bytes)
        order++;
    uint64_t pa = order <= FRAME_ORDER_MAX ? frame_alloc(order) : 0;
    if (pa)
        clean(pa, (size_t)PAGE_SIZE << order);
    return pa;
}

// Under the lock: the command queued, and the ITS done with it.
static bool command(uint64_t c0, uint64_t c1, uint64_t c2)
{
    if (dead)
        return false;
    uint64_t at = queue + write_at;
    uint64_t *c = machine_phys(at);
    c[0] = c0;
    c[1] = c1;
    c[2] = c2;
    c[3] = 0;
    clean(queue + (write_at & ~(uint32_t)(PAGE_SIZE - 1)), PAGE_SIZE);
    write_at = (write_at + 32) % PAGE_SIZE;
    wr64(GITS_CWRITER, write_at);
    uint64_t end = machine_now() + POLL_NS;
    while ((rd64(GITS_CREADR) & ~UINT64_C(0x1f)) != write_at) {
        // Stalled on a command, or gone: it is not asked again.
        if (rd64(GITS_CREADR) & 1 || machine_now() > end) {
            dead = true;
            klog("vectra: the ITS stopped taking commands\n");
            return false;
        }
    }
    return true;
}

static bool sync_core(unsigned core)
{
    return command(CMD_SYNC, 0, target[core]);
}

// ---- the tables the ITS asks for ----

static bool give_table(unsigned n, uint64_t entries, unsigned type)
{
    uint32_t at = GITS_BASER + 8 * n;
    uint64_t was = rd64(at);
    uint64_t entry = (was >> 48 & 0x1f) + 1;
    // The page size it will take: what reads back.
    wr64(at, CACHE_NC_BASER);
    uint64_t psize = (rd64(at) >> 8 & 3) == 0 ? 4096 : (rd64(at) >> 8 & 3) == 1 ? 16384 : 65536;
    uint64_t pages = (entries * entry + psize - 1) / psize;
    if (pages > 256)
        return false;
    uint64_t pa = table_frames(pages * psize);
    if (!pa)
        return false;
    uint64_t size_code = psize == 4096 ? 0 : psize == 16384 ? 1 : 2;
    uint64_t value = VALID | CACHE_NC_BASER | (uint64_t)type << 56 | (entry - 1) << 48 |
                     (pa & UINT64_C(0x0000fffffffff000)) | size_code << 8 | (pages - 1);
    wr64(at, value);
    return rd64(at) & VALID;
}

static bool start_its(void)
{
    // What firmware left is stopped first.
    wr32(GITS_CTLR, rd32(GITS_CTLR) & ~1u);
    uint64_t end = machine_now() + POLL_NS;
    while (!(rd32(GITS_CTLR) & 1u << 31))
        if (machine_now() > end)
            return false;
    uint64_t typer = rd64(GITS_TYPER);
    physical_target = typer >> 19 & 1;
    unsigned bits = (unsigned)(typer >> 13 & 0x1f) + 1;
    device_ids = 1u << (bits < 16 ? bits : 16);
    if (((typer >> 8 & 0x1f) + 1) < ID_BITS)
        return false;
    for (unsigned n = 0; n < 8; n++) {
        unsigned type = rd64(GITS_BASER + 8 * n) >> 56 & 7;
        if (type == 1 && !give_table(n, device_ids, type))
            return false;
        if (type == 4 && !give_table(n, VX_CORES_MAX, type))
            return false;
    }
    queue = table_frames(PAGE_SIZE);
    config = table_frames((1u << ID_BITS) - ITS_FIRST_LPI);
    if (!queue || !config)
        return false;
    wr64(GITS_CBASER, VALID | CACHE_NC_BASER | queue); // one page
    wr64(GITS_CWRITER, 0);
    wr32(GITS_CTLR, rd32(GITS_CTLR) | 1);
    return true;
}

void its_core_start(unsigned core, volatile uint32_t *redist)
{
    if (!up || core >= VX_CORES_MAX)
        return;
    volatile uint8_t *r = (volatile uint8_t *)redist;
    volatile uint32_t *ctlr = (volatile uint32_t *)(r + GICR_CTLR);
    uint64_t typer = *(volatile uint64_t *)(r + GICR_TYPER);
    LOCKED(&its_lock);
    // Once enabled it may not turn off, and its tables are not to be trusted.
    *ctlr &= ~1u;
    if (!(typer & 1) || *ctlr & 1)
        return;
    pending[core] = table_frames(65536);
    if (!pending[core])
        return;
    *(volatile uint64_t *)(r + GICR_PROPBASER) = config | CACHE_NC_GICR | (ID_BITS - 1);
    *(volatile uint64_t *)(r + GICR_PENDBASER) = pending[core] | CACHE_NC_GICR | PTZ;
    machine_dma_barrier();
    *ctlr |= 1;
    machine_dma_barrier();
    // Whether it can be turned off again is tried now, before anything is
    // mapped to it: a warm boot is refused where it cannot, since the next
    // kernel could neither move its tables nor use them (GICR_CTLR.CES says
    // so where it is implemented, and nothing does where it is not).
    *ctlr &= ~1u;
    uint64_t end = machine_now() + POLL_NS;
    while (*ctlr & 1u << 3 && machine_now() < end) {
    }
    clearable[core] = !(*ctlr & 1);
    *ctlr |= 1;
    redistributor[core] = r;
    uint64_t at = gicr_phys + (uint64_t)(r - gicr_base);
    target[core] =
        physical_target ? at & ADDRESS_51_12 & ~UINT64_C(0xffff) : (typer >> 8 & 0xffff) << 16;
    reachable[core] = command(CMD_MAPC, 0, VALID | target[core] | core) && sync_core(core);
}

// No lock: every other core is stopped, and one may have been holding it.
bool its_stop(void)
{
    if (!regs)
        return true;
    wr32(GITS_CTLR, rd32(GITS_CTLR) & ~1u);
    uint64_t end = machine_now() + POLL_NS;
    while (!(rd32(GITS_CTLR) & 1u << 31)) {
        if (machine_now() > end)
            return false;
    }
    for (unsigned i = 0; i < VX_CORES_MAX; i++) {
        if (!redistributor[i])
            continue;
        volatile uint32_t *ctlr = (volatile uint32_t *)(redistributor[i] + GICR_CTLR);
        *ctlr &= ~1u;
        while (*ctlr & 1u << 3) { // register write pending
            if (machine_now() > end)
                return false;
        }
        // Still on, and it went off when tried at start: its tables would be
        // written into the next kernel's memory.
        if (*ctlr & 1)
            return false;
    }
    return true;
}

bool its_can_stop(void)
{
    for (unsigned i = 0; i < VX_CORES_MAX; i++) {
        if (redistributor[i] && !clearable[i])
            return false;
    }
    return true;
}

bool its_init(const struct bootinfo *info, const struct iort *iort)
{
    if (!info->its)
        return false;
    table = iort;
    its_phys = info->its;
    gicr_phys = info->gicr;
    gicr_base = machine_phys(info->gicr);
    regs = machine_phys(info->its);
    LOCKED(&its_lock);
    up = start_its();
    if (!up)
        klog("vectra: the ITS is not driven\n");
    return up;
}

uint64_t its_doorbell(void)
{
    return up ? its_phys + (GITS_TRANSLATER & ~(PAGE_SIZE - 1)) : 0;
}

// ---- messages ----

// Under the lock: the device's translation table, made at first use and kept.
static uint32_t device_of(uint32_t id, struct device **out)
{
    for (uint32_t i = 0; i < n_devices; i++) {
        if (devices[i].id == id) {
            *out = &devices[i];
            return VX_OK;
        }
    }
    if (n_devices == DEVICES)
        return VX_LIMIT;
    uint64_t itt = table_frames(PAGE_SIZE); // 64 events of at most 16 bytes
    if (!itt)
        return VX_NO_MEMORY;
    if (!command(CMD_MAPD | (uint64_t)id << 32, EVENT_BITS - 1, VALID | itt)) {
        frame_free(itt, 0);
        return VX_UNSUPPORTED;
    }
    devices[n_devices] = (struct device){.id = id, .itt = itt};
    *out = &devices[n_devices++];
    return VX_OK;
}

static void set_config(uint32_t slot, uint8_t value)
{
    ((uint8_t *)machine_phys(config))[slot] = value;
    clean(config + (slot & ~(uint32_t)(PAGE_SIZE - 1)), PAGE_SIZE);
}

static struct vx_vector vector_of(uint32_t slot)
{
    return (struct vx_vector){.address = its_phys + GITS_TRANSLATER,
                              .data = messages[slot].event,
                              .core = messages[slot].core};
}

static uint32_t open_on(uint32_t id, uint32_t slot, unsigned core)
{
    struct device *d;
    uint32_t status = device_of(id, &d);
    if (status != VX_OK)
        return status;
    unsigned event = 0;
    while (event < 1u << EVENT_BITS && d->events >> event & 1)
        event++;
    if (event == 1u << EVENT_BITS)
        return VX_LIMIT;
    set_config(slot, LPI_ON);
    uint64_t head = (uint64_t)id << 32;
    if (!command(CMD_MAPTI | head, event | (uint64_t)(ITS_FIRST_LPI + slot) << 32, core) ||
        !command(CMD_INV | head, event, 0) || !sync_core(core))
        return VX_UNSUPPORTED;
    d->events |= UINT64_C(1) << event;
    messages[slot] = (struct message){true, (uint8_t)(d - devices), (uint8_t)event, (uint8_t)core};
    return VX_OK;
}

uint32_t machine_msi_slots(void)
{
    return up ? MSI_SLOTS : 0;
}

uint32_t machine_msi_open(uint32_t requester, uint32_t slot, unsigned core, struct vx_vector *out)
{
    uint32_t id = 0;
    bool known = false;
    for (uint32_t i = 0; !known && i < table->msis; i++) {
        const struct iort_msi *m = &table->msi[i];
        if (requester >= m->first && requester - m->first < m->count) {
            id = m->device + (requester - m->first);
            known = true;
        }
    }
    LOCKED(&its_lock);
    if (!known || id >= device_ids || core >= VX_CORES_MAX || !reachable[core])
        return VX_UNSUPPORTED;
    uint32_t status = open_on(id, slot, core);
    if (status == VX_OK)
        *out = vector_of(slot);
    return status;
}

uint32_t machine_msi_move(uint32_t slot, unsigned core, struct vx_vector *out)
{
    LOCKED(&its_lock);
    struct message *m = &messages[slot];
    if (!m->open || core >= VX_CORES_MAX || !reachable[core])
        return VX_UNSUPPORTED;
    uint64_t head = (uint64_t)devices[m->device].id << 32;
    if (!command(CMD_MOVI | head, m->event, core) || !sync_core(m->core) || !sync_core(core))
        return VX_UNSUPPORTED;
    m->core = (uint8_t)core;
    *out = vector_of(slot);
    return VX_OK;
}

void machine_msi_close(uint32_t slot)
{
    LOCKED(&its_lock);
    struct message *m = &messages[slot];
    if (!m->open)
        return;
    struct device *d = &devices[m->device];
    // Discarding clears one already pending.
    if (command(CMD_DISCARD | (uint64_t)d->id << 32, m->event, 0) && sync_core(m->core))
        d->events &= ~(UINT64_C(1) << m->event);
    set_config(slot, 0);
    m->open = false;
}

bool its_self_test(void)
{
    // The last device id of the table is nobody's on any bus.
    uint32_t slot = MSI_SLOTS - 1, id = device_ids - 1;
    uint32_t core = machine_core();
    bool seen = false;
    {
        LOCKED(&its_lock);
        if (!up || !reachable[core] || open_on(id, slot, core) != VX_OK ||
            !command(CMD_INT | (uint64_t)id << 32, messages[slot].event, 0))
            return false;
    }
    uint64_t end = machine_now() + POLL_NS;
    while (!seen && machine_now() < end) {
        uint64_t got = gic_take();
        if (got >= 1020 && got < ITS_FIRST_LPI)
            continue; // nothing yet
        seen = got == ITS_FIRST_LPI + slot;
        gic_end(got);
    }
    machine_msi_close(slot);
    return seen;
}
