// SPDX-License-Identifier: BSD-2-Clause
// The NVMe driver (M07-1; drivers §3.10): lib/nvme over one controller, one I/O
// queue and one vector. Disk I/O is by port sessions, read and written straight
// into the clients' buffers: op 1 read, 2 write, 3 flush; offset a block. info:
// blocks, block size, flags (1 read-only, 2 flush).
//
// What may be written is decided once, in the probe, from the boot partition
// BootInfo names (given as the boot facts) and the disk's own GPT. With the
// argument "dry" it is decided and said, and nothing is written.
//
//   status  blocks=N block=S writable=F-L,... dry=0|1 confined=0|1 model=M
#include <drvclass/block.h>
#include <drvclass/queue.h>
#include <drvhost/drvhost.h>
#include <nvme/nvme.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/startup.h>

#define SECOND UINT64_C(1000000000)
// devmgr ends a driver not ready in 10 s, and one silent for 6 s.
#define PROBE_MS 8000u
#define RESET_MS 2000u // each of stop and start
#define READ_PAGES 8u  // the probe's reads of the partition table

static struct {
    struct drv *drv;
    struct nvme nvme;
    struct drv_page page[6];
    struct handle table; // the probe's reads
    uint8_t *table_at;
    struct vx_segment table_segment[READ_PAGES];
    uint64_t table_segments;
    uint16_t vendor;
    uint64_t flags;
    struct port_server port;
    struct drvq q;
    bool stalled, stray, quiesced;
    bool lost;            // a probe's read did not come back
    uint64_t probe_until; // all the probe's waits end by then
    uint16_t said;        // the last status a command failed with
} blk;

static const struct drvq_ops queue_ops; // the queue's, below

// ---- the registers ----

static uint32_t read32(void *ctx, uint32_t offset)
{
    (void)ctx;
    volatile uint32_t *r = drv_bar(blk.drv, 0, offset, 4);
    return r ? *r : UINT32_MAX;
}

static void write32(void *ctx, uint32_t offset, uint32_t v)
{
    (void)ctx;
    volatile uint32_t *r = drv_bar(blk.drv, 0, offset, 4);
    if (r)
        *r = v;
}

static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    drv_sleep_us(us);
}

static uint64_t now_ns(void *ctx)
{
    (void)ctx;
    return drv_now();
}

// ---- the probe ----

// Takes what the unit has stopped so far, and says it.
static uint64_t drain_faults(void)
{
    uint64_t all = 0, n = 1;
    for (unsigned turn = 0; n && turn < 64; turn++) {
        struct vx_stream_fault fault[8];
        if (vx_stream_faults(blk.drv->stream, fault, 8, &n) != VX_OK)
            break;
        drv_say_faults("nvme", fault, n);
        all += n;
    }
    return all;
}

// For the gate: reads through the I/O queue, one command at a time, waited for.
static bool table_read(void *ctx, uint64_t block, uint32_t count, void *out)
{
    (void)ctx;
    uint32_t bs = blk.nvme.identity.block_size, most = READ_PAGES * VX_PAGE_SIZE / bs;
    while (count) {
        uint32_t n = count < most ? count : most;
        if (nvme_submit(&blk.nvme, 0, NVME_IO_READ, block, blk.table_segment,
                        (unsigned)blk.table_segments, n * bs) != NVME_SENT)
            return false;
        unsigned slot;
        uint16_t status;
        enum nvme_reaped got;
        while ((got = nvme_reap(&blk.nvme, &slot, &status)) == NVME_NOTHING) {
            if (drv_now() > blk.probe_until || nvme_failed(&blk.nvme)) {
                blk.lost = true; // its slot is still the controller's
                return false;
            }
            drv_sleep_us(100);
        }
        if (got != NVME_DONE || slot) {
            blk.lost = true;
            return false;
        }
        if (status)
            return false;
        memcpy(out, blk.table_at, (size_t)n * bs);
        out = (uint8_t *)out + (size_t)n * bs;
        block += n;
        count -= n;
    }
    return true;
}

// The boot partition's GUID, from the facts devmgr passes a block driver.
static void boot_partition(uint8_t guid[16])
{
    memset(guid, 0, 16);
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    uint64_t at = 0;
    if (!facts.value || vx_map(vx_self(), facts, 0, VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK)
        return;
    memcpy(guid, ((const struct vx_boot_facts *)(uintptr_t)at)->boot_partition, 16);
    (void)vx_unmap(vx_self(), at, VX_PAGE_SIZE);
}

static void say_gate(const char *why)
{
    const struct nvme_gate *g = &blk.nvme.gate;
    const char *serial = blk.nvme.identity.serial;
    const char *may = g->dry ? "would write" : "may write";
    if (why) {
        if (g->boot)
            vx_print("nvme: %s: writes nothing: %s (the boot partition is blocks %llu to %llu)",
                     serial, why, (unsigned long long)g->boot_range.first,
                     (unsigned long long)g->boot_range.last);
        else
            vx_print("nvme: %s: writes nothing: %s", serial, why);
        return;
    }
    for (unsigned i = 0; i < g->ranges; i++)
        vx_print("nvme: %s: %s blocks %llu to %llu (%s)", serial, may,
                 (unsigned long long)g->range[i].first, (unsigned long long)g->range[i].last,
                 i ? "the slot record" : "the boot partition");
}

static void choose(void)
{
    static uint8_t work[NVME_GATE_WORK];
    uint8_t guid[16];
    boot_partition(guid);
    const char *why = "no memory to read its partition table";
    uint64_t at = 0;
    if (vx_mem_create(READ_PAGES, VX_MEM_EAGER, 0, &blk.table) == VX_OK &&
        vx_map(vx_self(), blk.table, 0, READ_PAGES * VX_PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE,
               &at) == VX_OK &&
        vx_stream_attach(blk.drv->stream, blk.table, 0, READ_PAGES, VX_MAP_READ | VX_MAP_WRITE,
                         blk.table_segment, &blk.table_segments) == VX_OK &&
        blk.table_segments && blk.table_segments <= READ_PAGES) {
        blk.table_at = (uint8_t *)(uintptr_t)at;
        why = nvme_gate_choose(&blk.nvme.gate, table_read, nullptr, blk.nvme.identity.block_size,
                               blk.nvme.identity.blocks, guid, work);
    }
    say_gate(why);
}

static const char *probe(struct drv *d)
{
    blk.drv = d;
    uint32_t limit = 0;
    for (uint32_t bytes = 4 * NVME_REGISTERS; bytes > NVME_REGISTERS; bytes -= NVME_REGISTERS)
        if (drv_bar(d, 0, 0, bytes)) {
            limit = bytes;
            break;
        }
    if (!limit)
        return "its registers are not mapped";
    // The queues and the list of pointers the device only reads.
    static const uint32_t access[6] = {
        VX_MAP_READ, VX_MAP_READ | VX_MAP_WRITE, VX_MAP_READ, VX_MAP_READ | VX_MAP_WRITE,
        VX_MAP_READ, VX_MAP_READ | VX_MAP_WRITE,
    };
    for (unsigned i = 0; i < 6; i++)
        if (drv_page(d, access[i], &blk.page[i]) != VX_OK)
            return "no memory for the device";
    blk.vendor = (uint16_t)(d->config[0] | d->config[1] << 8);
    blk.nvme = (struct nvme){
        .hw = {read32, write32, sleep_us, now_ns, nullptr, limit},
        .page = {{blk.page[0].at, blk.page[0].address},
                 {blk.page[1].at, blk.page[1].address},
                 {blk.page[2].at, blk.page[2].address},
                 {blk.page[3].at, blk.page[3].address},
                 {blk.page[4].at, blk.page[4].address},
                 {blk.page[5].at, blk.page[5].address}},
    };
    blk.probe_until = drv_now() + PROBE_MS * UINT64_C(1000000);
    const char *why = nvme_bring_up(&blk.nvme, blk.vendor, PROBE_MS);
    // What was stopped before the controller was reset was its last owner's.
    uint64_t faults = drain_faults();
    if (why) {
        // A new instance has a new stream, which may not have been what stopped
        // it: worth another try.
        d->retry = faults > 0;
        return why;
    }
    const struct nvme_identity *id = &blk.nvme.identity;
    vx_print("nvme: %s, serial %s, firmware %s: %llu blocks of %u%s%s", id->model, id->serial,
             id->firmware, (unsigned long long)id->blocks, id->block_size,
             id->cache ? ", a write cache" : "", d->confined ? ", confined" : "");
    blk.nvme.gate.nsid = id->nsid;
    blk.nvme.gate.dry = vx_arg(1) && !strcmp(vx_arg(1), "dry");
    choose();
    if (blk.lost) {
        (void)nvme_disable(&blk.nvme, RESET_MS);
        d->retry = true;
        return "it did not answer for its partition table";
    }
    bool writes = blk.nvme.gate.ranges && !blk.nvme.gate.dry;
    blk.flags = (writes ? 0 : BLOCK_F_READ_ONLY) | (id->cache ? BLOCK_F_FLUSH : 0);
    drvq_init(&blk.q, &queue_ops, blk.nvme.depth, BLOCK_ALLOW_NS, BLOCK_PER_MIB_NS);
    // The probe's completions raised the vector.
    (void)vx_line_ack(d->line, 1);
    return nullptr;
}

// ---- port sessions ----

static void port_info_of(void *ctx, uint64_t *a, uint64_t *b, uint64_t *c)
{
    (void)ctx;
    *a = blk.nvme.identity.blocks;
    *b = blk.nvme.identity.block_size;
    *c = blk.flags;
}

static int32_t port_allocate_of(void *ctx, uint32_t pages, struct handle *memory,
                                struct vx_segment *segment, unsigned *segments, uint8_t **at)
{
    (void)ctx;
    (void)at; // the device alone reads and writes a disk's buffers
    uint64_t count = 0;
    static struct vx_segment found[PORT_PAGES];
    if (vx_mem_create(pages, VX_MEM_EAGER, 0, memory) != VX_OK)
        return PORT_ERROR_BUDGET;
    if (vx_stream_attach(blk.drv->stream, *memory, 0, pages, VX_MAP_READ | VX_MAP_WRITE, found,
                         &count) != VX_OK ||
        !count || count > PORT_PAGES) {
        vx_close(memory);
        return PORT_ERROR_BUDGET;
    }
    memcpy(segment, found, count * sizeof *found);
    *segments = (unsigned)count;
    return 0;
}

static void port_release_of(void *ctx, struct handle memory, const struct vx_segment *segment,
                            unsigned segments, uint32_t pages, uint8_t *at)
{
    (void)ctx;
    (void)segments;
    (void)at;
    (void)vx_stream_detach(blk.drv->stream, segment[0].address, pages);
    vx_close(&memory);
}

// False: nothing is taken now. What the gate or the memory's shape refuses is
// ended here: "no room" would queue it again for ever.
static bool submit(void *ctx, unsigned n, struct port_io *io)
{
    (void)ctx;
    if (blk.quiesced)
        return false;
    uint8_t opcode = io->op == BLOCK_OP_READ    ? NVME_IO_READ
                     : io->op == BLOCK_OP_WRITE ? NVME_IO_WRITE
                                                : NVME_IO_FLUSH;
    struct vx_segment segment[PORT_PAGES];
    memcpy(segment, io->segment, io->segments * sizeof *segment);
    // A test: this request's memory, a gigabyte outside every attach.
    if (blk.stray && blk.drv->confined && io->segments) {
        blk.stray = false;
        for (unsigned i = 0; i < io->segments; i++)
            segment[i].address += UINT64_C(1) << 30;
    }
    enum nvme_sent sent =
        nvme_submit(&blk.nvme, n, opcode, opcode == NVME_IO_FLUSH ? 0 : io->offset, segment,
                    io->segments, opcode == NVME_IO_FLUSH ? 0 : io->length);
    if (sent == NVME_SENT)
        return true;
    (void)drvq_take(&blk.q, n);
    port_complete(&blk.port, io, sent == NVME_DENIED ? PORT_ERROR_DENIED : PORT_ERROR_INVALID, 0);
    return true;
}

static void complete(void *ctx, struct port_io *io, int32_t status, uint32_t count)
{
    (void)ctx;
    port_complete(&blk.port, io, status, count);
}

// CC.EN off and seen off: only then does the controller reach no buffer.
static bool stop(void *ctx)
{
    (void)ctx;
    if (!nvme_disable(&blk.nvme, RESET_MS))
        return false;
    // What it faulted on is this reset's: one left behind would cause another.
    (void)drain_faults();
    return true;
}

static bool start(void *ctx)
{
    (void)ctx;
    blk.stalled = false;
    blk.q.allow_ns = BLOCK_ALLOW_NS;
    const char *why = nvme_bring_up(&blk.nvme, blk.vendor, RESET_MS);
    if (why)
        vx_print("nvme: %s: it does not come back: %s", blk.nvme.identity.serial, why);
    return !why;
}

static uint64_t now(void *ctx)
{
    (void)ctx;
    return drv_now();
}

static const struct drvq_ops queue_ops = {submit, complete, stop, start, now, nullptr};

static void port_issue_of(void *ctx, struct port_io *io)
{
    (void)ctx;
    int32_t error = blk.quiesced ? PORT_ERROR_ABORTED
                                 : block_check(io, blk.nvme.identity.blocks,
                                               blk.nvme.identity.block_size, blk.flags);
    // A disk with no write cache, or none of which may be written, has nothing
    // to flush.
    if (!error && io->op == BLOCK_OP_FLUSH && blk.nvme.gate.dry)
        error = PORT_ERROR_DENIED;
    if (error || (io->op == BLOCK_OP_FLUSH && blk.flags != BLOCK_F_FLUSH))
        port_complete(&blk.port, io, error, 0);
    else
        drvq_give(&blk.q, io);
}

static void port_cancel_of(void *ctx, unsigned client)
{
    (void)ctx;
    drvq_cancel(&blk.q, client);
}

static const struct port_host_ops host = {port_info_of,  port_allocate_of, port_release_of,
                                          port_issue_of, port_cancel_of,   nullptr};

// The controller failed or did not answer (drivers §3.7).
static void after_reset(bool going, const char *why)
{
    if (!going) {
        vx_print("nvme: %s: the controller keeps failing (%s)", blk.nvme.identity.serial, why);
        vx_exits(1, "nvme: the controller keeps failing");
    }
    vx_print("nvme: %s: reset after %s", blk.nvme.identity.serial, why);
}

static uint64_t deadline(void)
{
    return blk.quiesced ? 0 : drvq_deadline(&blk.q);
}

static void expired(void)
{
    if (blk.quiesced)
        return;
    bool reset;
    bool going = drvq_expire(&blk.q, &reset);
    if (reset)
        after_reset(going, "no answer");
}

// Falls silent, with a second's patience: the next requests run out.
static void stall(void)
{
    blk.stalled = true;
    blk.q.allow_ns = SECOND;
}

static void interrupted(void)
{
    // Ack before the queue is read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(blk.drv->line, 1);
    if (blk.stalled || blk.quiesced)
        return;
    if (nvme_gone(&blk.nvme)) {
        vx_print("nvme: %s: the controller is gone", blk.nvme.identity.serial);
        vx_exits(1, "nvme: the controller is gone");
    }
    // A DMA the unit stopped is the device's failure, whatever it says of the
    // request (§3.4).
    struct vx_stream_fault fault[4];
    uint64_t faults = 0;
    if (vx_stream_faults(blk.drv->stream, fault, 4, &faults) == VX_OK && faults) {
        drv_say_faults("nvme", fault, faults);
        after_reset(drvq_reset(&blk.q, PORT_ERROR_IO), "a DMA fault");
        return;
    }
    if (nvme_failed(&blk.nvme)) {
        after_reset(drvq_reset(&blk.q, PORT_ERROR_IO), "a fatal status");
        return;
    }
    unsigned slot;
    uint16_t status;
    enum nvme_reaped got;
    // No more than the queue holds a turn.
    for (unsigned i = 0; i < NVME_QUEUE; i++) {
        got = nvme_reap(&blk.nvme, &slot, &status);
        if (got == NVME_NOTHING)
            break;
        struct port_io *io = got == NVME_DONE ? drvq_take(&blk.q, slot) : nullptr;
        if (!io) {
            after_reset(drvq_reset(&blk.q, PORT_ERROR_IO), "a completion of no command");
            return;
        }
        if (status && status != blk.said) {
            blk.said = status;
            vx_print("nvme: %s: a command failed with status %x", blk.nvme.identity.serial,
                     (unsigned)status);
        }
        port_complete(&blk.port, io, status ? PORT_ERROR_IO : 0, status ? 0 : io->length);
    }
    drvq_feed(&blk.q);
}

static void status_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    const struct nvme_identity *id = &blk.nvme.identity;
    const struct nvme_gate *g = &blk.nvme.gate;
    nodetree_printf(out, "blocks=%llu block=%u writable=", (unsigned long long)id->blocks,
                    id->block_size);
    for (unsigned i = 0; i < g->ranges; i++)
        nodetree_printf(out, "%s%llu-%llu", i ? "," : "", (unsigned long long)g->range[i].first,
                        (unsigned long long)g->range[i].last);
    nodetree_printf(out, "%s dry=%u confined=%u model=%s serial=%s\n", g->ranges ? "" : "-",
                    g->dry ? 1u : 0u, blk.drv->confined ? 1u : 0u, id->model, id->serial);
}

// Stopped for good: nothing is submitted, expired or reset after it, so that no
// deadline falling due before devmgr ends this instance turns it on again.
static bool quiesce(void)
{
    blk.quiesced = true;
    return nvme_shutdown(&blk.nvme);
}

static void stray(void)
{
    blk.stray = true;
}

int vx_main(void)
{
    static const struct driver driver = {.name = "nvme",
                                         .probe = probe,
                                         .status = status_text,
                                         .interrupted = interrupted,
                                         .quiesce = quiesce,
                                         .deadline = deadline,
                                         .expired = expired,
                                         .stall = stall,
                                         .stray = stray,
                                         .port = &blk.port,
                                         .host = &host};
    drv_run(&driver);
}
