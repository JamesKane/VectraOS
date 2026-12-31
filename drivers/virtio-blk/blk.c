// SPDX-License-Identifier: BSD-2-Clause
// The virtio block driver (drivers §3.10, §6.2): one request queue, one vector.
// It reads its first sector before it answers anyone, which is its probe. Disk
// I/O is by port sessions (drivers §3.9): op 1 read, 2 write, 3 flush; offset a
// sector of 512 bytes. info: sectors, sector size, flags (1 read-only, 2 flush).
//
//   status  sectors=N readonly=0|1 confined=0|1
#include <drvvirtio/drvvirtio.h>
#include <drvhost/drvhost.h>
#include <rt/format.h>
#include <rt/string.h>
#include <virtio/virtio.h>

#define F_RO (UINT64_C(1) << 5)
#define F_FLUSH (UINT64_C(1) << 9)
#define REQUEST_IN 0u
#define REQUEST_OUT 1u
#define REQUEST_FLUSH 4u
#define OP_READ 1u
#define OP_WRITE 2u
#define OP_FLUSH 3u
#define SLOTS (PORT_CLIENTS * PORT_DEPTH)
#define SECOND UINT64_C(1000000000)

struct request {
    uint32_t type, reserved;
    uint64_t sector;
    uint8_t status;
};

// One port submission at the device; its header and status are in the slot's
// part of the request page.
struct slot {
    struct port_io *io;
    uint64_t deadline;
};
#define SLOT_BYTES (VX_PAGE_SIZE / SLOTS)
static_assert(SLOT_BYTES >= sizeof(struct request));

static struct {
    struct drv *drv;
    struct drv_virtio dev;
    struct virtq queue;
    struct drv_page rings, request, data;
    struct handle wait;
    uint64_t sectors, features;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    struct port_server port;
    struct slot slot[SLOTS];
    struct drv_page slots;
    struct port_io *waiting[SLOTS]; // for room in the queue, oldest first
    unsigned first, waits;
    // Resets, and when the first of those counted was.
    unsigned resets;
    uint64_t reset_since;
    bool stalled;
    int kick[PORT_CLIENTS];
} blk;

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
// completion may have, and a burst leaves older ones first: all are taken, for
// a tenth of a second.
static bool faulted(uint64_t address)
{
    bool found = false;
    for (uint64_t end = drv_now() + SECOND / 10; !found && drv_now() < end; drv_sleep_us(1000)) {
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
        (void)read_to(0, blk.data.address, at[i], drv_now() + SECOND / 2);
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
    *c = (blk.features & F_RO ? 1u : 0u) | (blk.features & F_FLUSH ? 2u : 0u);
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
static bool submit(struct port_io *io)
{
    unsigned n = 0;
    while (n < SLOTS && blk.slot[n].io)
        n++;
    if (n == SLOTS || blk.queue.free_count < io->segments + 2u)
        return false;
    struct request *r = (struct request *)(void *)(blk.slots.at + n * SLOT_BYTES);
    uint64_t at = blk.slots.address + n * SLOT_BYTES;
    *r = (struct request){.type = io->op == OP_READ    ? REQUEST_IN
                                  : io->op == OP_WRITE ? REQUEST_OUT
                                                       : REQUEST_FLUSH,
                          .sector = io->op == OP_FLUSH ? 0 : io->offset,
                          .status = 0xff};
    struct virtq_segment segment[PORT_PAGES + 2];
    unsigned count = 0;
    segment[count++] = (struct virtq_segment){at, 16, false};
    for (unsigned i = 0; i < io->segments; i++)
        segment[count++] = (struct virtq_segment){
            io->segment[i].address, (uint32_t)io->segment[i].length, io->op == OP_READ};
    segment[count++] = (struct virtq_segment){at + offsetof(struct request, status), 1, true};
    uint64_t outstanding = io->length;
    for (unsigned i = 0; i < SLOTS; i++)
        outstanding += blk.slot[i].io ? blk.slot[i].io->length : 0;
    // 30 s and a second for each MiB at the device (drivers §3.10).
    uint64_t allowed = 30 * SECOND + (outstanding >> 20) * SECOND;
    blk.slot[n].deadline = drv_now() + (blk.stalled ? SECOND : allowed);
    blk.slot[n].io = io;
    if (!virtq_add(&blk.queue, segment, count, &blk.slot[n])) {
        blk.slot[n].io = nullptr;
        return false;
    }
    virtq_kick(&blk.dev.hw, &blk.queue);
    return true;
}

static void port_issue_of(void *ctx, struct port_io *io)
{
    (void)ctx;
    uint64_t sectors = io->length / 512;
    bool data = io->op == OP_READ || io->op == OP_WRITE;
    enum port_error error = 0;
    if (!data && io->op != OP_FLUSH)
        error = PORT_ERROR_UNSUPPORTED;
    else if (data && (!io->length || io->length % 512 || io->offset > blk.sectors ||
                      sectors > blk.sectors - io->offset))
        error = PORT_ERROR_INVALID;
    else if (!data && io->length)
        error = PORT_ERROR_INVALID;
    else if (io->op == OP_WRITE && blk.features & F_RO)
        error = PORT_ERROR_UNSUPPORTED;
    // A disk with no write cache has nothing to flush.
    if (error || (io->op == OP_FLUSH && !(blk.features & F_FLUSH))) {
        port_complete(&blk.port, io, (int32_t)error, 0);
        return;
    }
    if (blk.waits || !submit(io))
        blk.waiting[(blk.first + blk.waits++) % SLOTS] = io;
}

// What waits of a client that has gone never reaches the device.
static void port_cancel_of(void *ctx, unsigned client)
{
    (void)ctx;
    unsigned kept = 0, waits = blk.waits;
    static struct port_io *left[SLOTS];
    for (unsigned i = 0; i < waits; i++) {
        struct port_io *io = blk.waiting[(blk.first + i) % SLOTS];
        if (io->client == client)
            port_complete(&blk.port, io, PORT_ERROR_ABORTED, 0);
        else
            left[kept++] = io;
    }
    memcpy(blk.waiting, left, kept * sizeof left[0]);
    blk.first = 0;
    blk.waits = kept;
}

static const struct port_host_ops host = {port_info_of,  port_allocate_of, port_release_of,
                                          port_issue_of, port_cancel_of,   nullptr};

static void feed(void)
{
    while (blk.waits && submit(blk.waiting[blk.first])) {
        blk.first = (blk.first + 1) % SLOTS;
        blk.waits--;
    }
}

// The device failed or did not answer (drivers §3.7): stopped, what it had
// fails with why, and it is brought up again. The third in a minute ends the
// driver instead.
static void reset_device(enum port_error why)
{
    uint64_t now = drv_now();
    if (now - blk.reset_since > 60 * SECOND) {
        blk.reset_since = now;
        blk.resets = 0;
    }
    // A device that will not stop still has the buffers: only devmgr's reset of
    // the function may take them back.
    if (++blk.resets >= 3 || virtio_reset(&blk.dev.hw) != VIRTIO_OK)
        vx_exits(1, "virtio-blk: the device keeps failing");
    for (unsigned n = 0; n < SLOTS; n++) {
        struct port_io *io = blk.slot[n].io;
        blk.slot[n].io = nullptr;
        if (io)
            port_complete(&blk.port, io, why, 0);
    }
    blk.stalled = false;
    if (bring_up())
        vx_exits(1, "virtio-blk: the device does not come back");
    vx_print("virtio-blk: reset after %s", why == PORT_ERROR_TIMED_OUT ? "no answer" : "a fault");
    feed();
}

static uint64_t deadline(void)
{
    uint64_t first = 0;
    for (unsigned n = 0; n < SLOTS; n++)
        if (blk.slot[n].io && (!first || blk.slot[n].deadline < first))
            first = blk.slot[n].deadline;
    return first;
}

static void expired(void)
{
    uint64_t at = deadline();
    if (at && at <= drv_now())
        reset_device(PORT_ERROR_TIMED_OUT);
}

static void stall(void)
{
    blk.stalled = true;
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
        reset_device(PORT_ERROR_IO);
        return;
    }
    uint32_t written;
    struct slot *done;
    while ((done = virtq_done(&blk.queue, &written)) && done->io) {
        unsigned n = (unsigned)(done - blk.slot);
        const struct request *r = (const struct request *)(void *)(blk.slots.at + n * SLOT_BYTES);
        struct port_io *io = done->io;
        done->io = nullptr;
        bool good = !r->status;
        port_complete(&blk.port, io, good ? 0 : PORT_ERROR_IO, good ? io->length : 0);
    }
    // A device that gives back what it was not given is not one to go on with:
    // the next instance resets it.
    if (blk.queue.broken || virtio_needs_reset(&blk.dev.hw))
        vx_exits(1, "virtio-blk: the device has failed");
    feed();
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
                                         .port = &blk.port,
                                         .host = &host};
    drv_run(&driver);
}
