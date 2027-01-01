// SPDX-License-Identifier: BSD-2-Clause
// The virtio block driver (drivers §3.10, §6.2): one request queue, one vector.
// It reads its first sector before it answers anyone, which is its probe. Disk
// I/O is by port sessions (drivers §3.9): op 1 read, 2 write, 3 flush; offset a
// sector of 512 bytes. info: sectors, sector size, flags (1 read-only, 2 flush).
//
//   status  sectors=N readonly=0|1 confined=0|1
#include <drvclass/block.h>
#include <drvclass/queue.h>
#include <drvhost/drvhost.h>
#include <drvvirtio/drvvirtio.h>
#include <rt/format.h>
#include <rt/string.h>
#include <virtio/virtio.h>

#define F_RO (UINT64_C(1) << 5)
#define F_FLUSH (UINT64_C(1) << 9)
#define REQUEST_IN 0u
#define REQUEST_OUT 1u
#define REQUEST_FLUSH 4u
#define SLOTS DRVQ_SLOTS
#define SECOND UINT64_C(1000000000)

struct request {
    uint32_t type, reserved;
    uint64_t sector;
    uint8_t status;
};

// A request's header and status are in its slot's part of the request page.
#define SLOT_BYTES (VX_PAGE_SIZE / SLOTS)
static_assert(SLOT_BYTES >= sizeof(struct request));

static struct {
    struct drv *drv;
    struct drv_virtio dev;
    struct virtq queue;
    struct drv_page rings, request, data;
    struct handle wait;
    uint64_t sectors, features, flags;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    struct port_server port;
    struct drvq q;
    struct drv_page slots;
    bool stalled, stray;
    int kick[PORT_CLIENTS];
} blk;

static const struct drvq_ops queue_ops; // the queue's, below

// Reads one sector to where the device is told, and waits for it until end.
static bool read_to(uint64_t sector, uint64_t address, uint64_t status, uint64_t end)
{
    struct request *r = (struct request *)(void *)blk.request.at;
    *r = (struct request){.type = REQUEST_IN, .sector = sector, .status = 0xff};
    const struct virtq_segment segments[3] = {
        {blk.request.address, 16, false}, {address, 512, true}, {status, 1, true}};
    if (!virtq_add(&blk.queue, segments, 3, r))
        return false;
    virtq_kick(&blk.dev.hw, &blk.queue);
    for (;;) {
        struct vx_event event;
        uint64_t count = 0;
        if (vx_waitset_wait(blk.wait, &event, 1, end, 0, &count) != VX_OK || !count)
            return false;
        // Ack before the ring is read: a vector is never masked (drivers §3.5).
        (void)vx_line_ack(blk.drv->line, 1);
        uint32_t written;
        if (virtq_done(&blk.queue, &written) == r)
            return !r->status && written == 513;
        if (blk.queue.broken)
            return false;
    }
}

static bool read_sector(uint64_t sector)
{
    return read_to(sector, blk.data.address, blk.request.address + offsetof(struct request, status),
                   drv_now() + 5 * SECOND);
}

// From reset to DRIVER_OK: also how a device that has failed is taken back.
static const char *bring_up(void)
{
    // Behind a unit the device must translate: one that goes around it would
    // be given addresses that are not memory's.
    uint64_t required = VIRTIO_F_VERSION_1 | (blk.drv->confined ? VIRTIO_F_ACCESS_PLATFORM : 0);
    if (virtio_negotiate(&blk.dev.hw, required, F_RO | F_FLUSH | VIRTIO_F_ACCESS_PLATFORM,
                         &blk.features) != VIRTIO_OK)
        return "it offers no features this driver can use";
    // Reset, it holds no address of the queue: the memory may be used again.
    memset(blk.rings.at, 0, VIRTQ_BYTES);
    if (virtq_setup(&blk.dev.hw, &blk.queue, 0, blk.rings.at, blk.rings.address, 0) != VIRTIO_OK)
        return "no request queue";
    virtio_ready(&blk.dev.hw);
    return nullptr;
}

// Whether a write was stopped in address's page. Records arrive after the
// completion may have, and a burst leaves older ones first: all are taken, until
// it is among them. It is bound to come, however slow the machine: one that
// never does holds the boot, whose log says what it waits for.
static bool faulted(uint64_t address)
{
    bool found = false;
    for (unsigned turns = 1; !found; turns++, drv_sleep_us(1000)) {
        if (turns % 5000 == 0)
            vx_print("virtio-blk: still waiting for the fault at %llx",
                     (unsigned long long)address);
        struct vx_stream_fault fault[8];
        uint64_t n = 0;
        do {
            if (vx_stream_faults(blk.drv->stream, fault, 8, &n) != VX_OK)
                return false;
            for (uint64_t i = 0; i < n; i++)
                found |= fault[i].address / VX_PAGE_SIZE == address / VX_PAGE_SIZE &&
                         fault[i].direction & VX_MAP_WRITE;
        } while (n);
    }
    return found;
}

// On the test disk, behind a unit: a write outside every attach and a write to
// a read-only one are both stopped and reported, and the device works after.
static void provoke(void)
{
    struct drv_page readonly;
    if (drv_page(blk.drv, VX_MAP_READ, &readonly) != VX_OK)
        return;
    uint64_t outside = blk.data.address + (UINT64_C(1) << 30);
    const uint64_t at[2] = {outside, readonly.address};
    static const char *const name[2] = {"outside", "readonly"};
    for (unsigned i = 0; i < 2; i++) {
        // The device may well call this a success: the fault is what says it
        // failed (§3.4), and the driver takes the device back.
        // The one byte of status, so that the unit is not flooded: a stream that
        // faults hundreds of times is quenched for good (M04-2 §4.7).
        (void)read_to(0, blk.data.address, at[i], drv_now() + 5 * SECOND);
        bool untouched = !i || !readonly.at[0];
        bool stopped = faulted(at[i]);
        vx_print("vx-check: iommu.%s %s", name[i],
                 stopped && untouched && !bring_up() ? "pass" : "fail");
    }
    memset(blk.data.at, 0, 512);
    vx_print("vx-check: iommu.recovered %s",
             read_sector(0) && !memcmp(blk.data.at, "VECTRA-DISK", 11) ? "pass" : "fail");
}

static const char *probe(struct drv *d)
{
    blk.drv = d;
    if (!drv_virtio_start(&blk.dev, blk.drv))
        return "no modern virtio registers";
    if (drv_page(blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.rings) != VX_OK ||
        drv_page(blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.request) != VX_OK ||
        drv_page(blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.data) != VX_OK ||
        drv_page(blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.slots) != VX_OK)
        return "no memory for the device";
    if (vx_waitset_create(&blk.wait) != VX_OK ||
        vx_waitset_watch(blk.wait, blk.drv->line, 1, 0, 0) != VX_OK)
        return "no way to wait";
    const char *why = bring_up();
    if (why)
        return why;
    // A request of the most pieces, its header and its status.
    if (blk.queue.size < PORT_PAGES + 2)
        return "its queue is too small";
    blk.sectors = virtio_config64(&blk.dev.hw, 0);
    blk.flags = (blk.features & F_RO ? BLOCK_F_READ_ONLY : 0) |
                (blk.features & F_FLUSH ? BLOCK_F_FLUSH : 0);
    drvq_init(&blk.q, &queue_ops, SLOTS, BLOCK_ALLOW_NS, BLOCK_PER_MIB_NS);
    if (!read_sector(0))
        return "its first sector cannot be read";
    vx_print("virtio-blk: %llu sectors%s", (unsigned long long)blk.sectors,
             d->confined ? ", confined" : "");
    // The test disk says what it is in its first bytes.
    if (!memcmp(blk.data.at, "VECTRA-DISK", 11)) {
        vx_print("vx-check: virtio-blk.read pass");
        if (d->confined)
            provoke();
    }
    // From here the framework's dispatcher waits on the line.
    vx_close(&blk.wait);
    return nullptr;
}

// ---- port sessions ----

static void port_info_of(void *ctx, uint64_t *a, uint64_t *b, uint64_t *c)
{
    (void)ctx;
    *a = blk.sectors;
    *b = 512;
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

// False: no room in the queue yet.
static bool submit(void *ctx, unsigned n, struct port_io *io)
{
    (void)ctx;
    if (blk.queue.free_count < io->segments + 2u)
        return false;
    struct request *r = (struct request *)(void *)(blk.slots.at + n * SLOT_BYTES);
    uint64_t at = blk.slots.address + n * SLOT_BYTES;
    *r = (struct request){.type = io->op == BLOCK_OP_READ    ? REQUEST_IN
                                  : io->op == BLOCK_OP_WRITE ? REQUEST_OUT
                                                             : REQUEST_FLUSH,
                          .sector = io->op == BLOCK_OP_FLUSH ? 0 : io->offset,
                          .status = 0xff};
    struct virtq_segment segment[PORT_PAGES + 2];
    unsigned count = 0;
    segment[count++] = (struct virtq_segment){at, 16, false};
    for (unsigned i = 0; i < io->segments; i++)
        segment[count++] = (struct virtq_segment){
            io->segment[i].address, (uint32_t)io->segment[i].length, io->op == BLOCK_OP_READ};
    uint64_t status = at + offsetof(struct request, status);
    // A test: the one byte of status, a gigabyte outside every attach.
    if (blk.stray)
        status += UINT64_C(1) << 30;
    blk.stray = false;
    segment[count++] = (struct virtq_segment){status, 1, true};
    // The cookie is the slot's number, from 1.
    if (!virtq_add(&blk.queue, segment, count, (void *)(uintptr_t)(n + 1)))
        return false;
    virtq_kick(&blk.dev.hw, &blk.queue);
    return true;
}

static void complete(void *ctx, struct port_io *io, int32_t status, uint32_t count)
{
    (void)ctx;
    port_complete(&blk.port, io, status, count);
}

static bool stop(void *ctx)
{
    (void)ctx;
    if (virtio_reset(&blk.dev.hw) != VIRTIO_OK)
        return false;
    // What it faulted on is this reset's: one left behind would cause another.
    struct vx_stream_fault fault[4];
    uint64_t n = 1;
    for (unsigned turn = 0; n && turn < 16; turn++)
        if (vx_stream_faults(blk.drv->stream, fault, 4, &n) != VX_OK)
            break;
    return true;
}

static bool start(void *ctx)
{
    (void)ctx;
    blk.stalled = false;
    blk.q.allow_ns = BLOCK_ALLOW_NS;
    return !bring_up();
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
    int32_t error = block_check(io, blk.sectors, 512, blk.flags);
    // A disk with no write cache has nothing to flush.
    if (error || (io->op == BLOCK_OP_FLUSH && !(blk.flags & BLOCK_F_FLUSH)))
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

// The device failed or did not answer (drivers §3.7).
static void after_reset(bool going, int32_t why)
{
    // Said here too: the log is where an end is looked into.
    if (!going) {
        vx_print("virtio-blk: the device keeps failing");
        vx_exits(1, "virtio-blk: the device keeps failing");
    }
    vx_print("virtio-blk: reset after %s", why == PORT_ERROR_TIMED_OUT ? "no answer" : "a fault");
}

static uint64_t deadline(void)
{
    return drvq_deadline(&blk.q);
}

static void expired(void)
{
    bool reset;
    bool going = drvq_expire(&blk.q, &reset);
    if (reset)
        after_reset(going, PORT_ERROR_TIMED_OUT);
}

// Falls silent, with a second's patience: the next requests run out.
static void stall(void)
{
    blk.stalled = true;
    blk.q.allow_ns = SECOND;
}

static void interrupted(void)
{
    // Ack before the ring is read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(blk.drv->line, 1);
    if (blk.stalled)
        return;
    // A DMA the unit stopped is the device's failure, whatever it says of the
    // request (§3.4).
    struct vx_stream_fault fault[4];
    uint64_t faults = 0;
    if (vx_stream_faults(blk.drv->stream, fault, 4, &faults) == VX_OK && faults) {
        drv_say_faults("virtio-blk", fault, faults);
        after_reset(drvq_reset(&blk.q, PORT_ERROR_IO), PORT_ERROR_IO);
        return;
    }
    uint32_t written;
    void *done;
    while ((done = virtq_done(&blk.queue, &written))) {
        unsigned n = (unsigned)(uintptr_t)done - 1;
        struct port_io *io = drvq_take(&blk.q, n);
        if (!io)
            break;
        const struct request *r = (const struct request *)(void *)(blk.slots.at + n * SLOT_BYTES);
        bool good = !r->status;
        port_complete(&blk.port, io, good ? 0 : PORT_ERROR_IO, good ? io->length : 0);
    }
    // A device that gives back what it was not given is not one to go on with:
    // the next instance resets it.
    if (blk.queue.broken || virtio_needs_reset(&blk.dev.hw)) {
        vx_print("virtio-blk: the device has failed");
        vx_exits(1, "virtio-blk: the device has failed");
    }
    drvq_feed(&blk.q);
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "sectors=%llu readonly=%u confined=%u\n", (unsigned long long)blk.sectors,
                    blk.features & F_RO ? 1u : 0u, blk.drv->confined ? 1u : 0u);
}

static bool quiesce(void)
{
    return virtio_reset(&blk.dev.hw) == VIRTIO_OK;
}

static void stray(void)
{
    blk.stray = true;
}

int vx_main(void)
{
    static const struct driver driver = {.name = "virtio-blk",
                                         .probe = probe,
                                         .status = status,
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
