// SPDX-License-Identifier: BSD-2-Clause
// The virtio block driver (drivers §3.10, §6.2): one request queue, one vector.
// It reads its first sector before it answers anyone, which is its probe. Disk
// I/O is by port sessions (drivers §3.9): op 1 read, 2 write, 3 flush; offset a
// sector of 512 bytes. info: sectors, sector size, flags (1 read-only, 2 flush).
//
//   status  sectors=N readonly=0|1 confined=0|1
#include <drv/drv.h>
#include <nodeserve/nodeserve.h>
#include <port/kit.h>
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
};
#define SLOT_BYTES (VX_PAGE_SIZE / SLOTS)
static_assert(SLOT_BYTES >= sizeof(struct request));

static struct {
    struct drv drv;
    struct virtio_layout layout;
    struct virtio_hw hw;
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
    int kick[PORT_CLIENTS];
} blk;

static uint32_t config_read(void *ctx, uint32_t offset, unsigned width)
{
    (void)ctx;
    volatile uint8_t *p = blk.drv.config + offset;
    if (offset > VX_PAGE_SIZE - width || offset % width)
        return 0;
    return width == 1 ? *p : width == 2 ? *(volatile uint16_t *)p : *(volatile uint32_t *)p;
}

static volatile void *reg(enum virtio_region r, uint32_t offset, unsigned width)
{
    const struct virtio_place *p = &blk.layout.region[r];
    if (offset > p->length || width > p->length - offset)
        return nullptr;
    return drv_bar(&blk.drv, p->bar, (uint64_t)p->offset + offset, width);
}

static uint32_t reg_read(void *ctx, enum virtio_region r, uint32_t offset, unsigned width)
{
    (void)ctx;
    volatile void *p = reg(r, offset, width);
    if (!p)
        return 0;
    return width == 1   ? *(volatile uint8_t *)p
           : width == 2 ? *(volatile uint16_t *)p
                        : *(volatile uint32_t *)p;
}

static void reg_write(void *ctx, enum virtio_region r, uint32_t offset, unsigned width, uint32_t v)
{
    (void)ctx;
    volatile void *p = reg(r, offset, width);
    if (!p)
        return;
    if (width == 1)
        *(volatile uint8_t *)p = (uint8_t)v;
    else if (width == 2)
        *(volatile uint16_t *)p = (uint16_t)v;
    else
        *(volatile uint32_t *)p = v;
}

static uint64_t now(void)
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
    return ticks / hz * SECOND + ticks % hz * SECOND / hz;
}

static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        (void)vx_signal_wait(never, 1, now() + us * UINT64_C(1000), 0, &bits);
    vx_close(&never);
}

// Reads one sector to where the device is told, and waits for it until end.
static bool read_to(uint64_t sector, uint64_t address, uint64_t status, uint64_t end)
{
    struct request *r = (struct request *)(void *)blk.request.at;
    *r = (struct request){.type = REQUEST_IN, .sector = sector, .status = 0xff};
    const struct virtq_segment segments[3] = {
        {blk.request.address, 16, false}, {address, 512, true}, {status, 1, true}};
    if (!virtq_add(&blk.queue, segments, 3, r))
        return false;
    virtq_kick(&blk.hw, &blk.queue);
    for (;;) {
        struct vx_event event;
        uint64_t count = 0;
        if (vx_waitset_wait(blk.wait, &event, 1, end, 0, &count) != VX_OK || !count)
            return false;
        // Ack before the ring is read: a vector is never masked (drivers §3.5).
        (void)vx_line_ack(blk.drv.line, 1);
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
                   now() + 5 * SECOND);
}

// From reset to DRIVER_OK: also how a device that has failed is taken back.
static const char *bring_up(void)
{
    // Behind a unit the device must translate: one that goes around it would
    // be given addresses that are not memory's.
    uint64_t required = VIRTIO_F_VERSION_1 | (blk.drv.confined ? VIRTIO_F_ACCESS_PLATFORM : 0);
    if (virtio_negotiate(&blk.hw, required, F_RO | F_FLUSH | VIRTIO_F_ACCESS_PLATFORM,
                         &blk.features) != VIRTIO_OK)
        return "it offers no features this driver can use";
    // Reset, it holds no address of the queue: the memory may be used again.
    memset(blk.rings.at, 0, VIRTQ_BYTES);
    if (virtq_setup(&blk.hw, &blk.queue, 0, blk.rings.at, blk.rings.address, 0) != VIRTIO_OK)
        return "no request queue";
    virtio_ready(&blk.hw);
    return nullptr;
}

// Whether a write was stopped in address's page. Records arrive after the
// completion may have, and a burst leaves older ones first: all are taken, for
// a tenth of a second.
static bool faulted(uint64_t address)
{
    bool found = false;
    for (uint64_t end = now() + SECOND / 10; !found && now() < end; sleep_us(nullptr, 1000)) {
        struct vx_stream_fault fault[8];
        uint64_t n = 0;
        do {
            if (vx_stream_faults(blk.drv.stream, fault, 8, &n) != VX_OK)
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
    if (drv_page(&blk.drv, VX_MAP_READ, &readonly) != VX_OK)
        return;
    uint64_t outside = blk.data.address + (UINT64_C(1) << 30);
    const uint64_t at[2] = {outside, readonly.address};
    static const char *const name[2] = {"outside", "readonly"};
    for (unsigned i = 0; i < 2; i++) {
        // The device may well call this a success: the fault is what says it
        // failed (§3.4), and the driver takes the device back.
        // The one byte of status, so that the unit is not flooded: a stream that
        // faults hundreds of times is quenched for good (M04-2 §4.7).
        (void)read_to(0, blk.data.address, at[i], now() + SECOND / 2);
        bool untouched = !i || !readonly.at[0];
        bool stopped = faulted(at[i]);
        vx_print("vx-check: iommu.%s %s", name[i],
                 stopped && untouched && !bring_up() ? "pass" : "fail");
    }
    memset(blk.data.at, 0, 512);
    vx_print("vx-check: iommu.recovered %s",
             read_sector(0) && !memcmp(blk.data.at, "VECTRA-DISK", 11) ? "pass" : "fail");
}

static const char *probe(void)
{
    if (!drv_start(&blk.drv))
        return "the grant is not whole";
    if (!virtio_layout(config_read, nullptr, &blk.layout))
        return "no modern virtio registers";
    blk.hw =
        (struct virtio_hw){reg_read, reg_write, sleep_us, nullptr, blk.layout.notify_multiplier};
    if (drv_page(&blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.rings) != VX_OK ||
        drv_page(&blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.request) != VX_OK ||
        drv_page(&blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.data) != VX_OK)
        return "no memory for the device";
    if (vx_waitset_create(&blk.wait) != VX_OK ||
        vx_waitset_watch(blk.wait, blk.drv.line, 1, 0, 0) != VX_OK)
        return "no way to wait";
    const char *why = bring_up();
    if (why)
        return why;
    blk.sectors = virtio_config64(&blk.hw, 0);
    if (!read_sector(0))
        return "its first sector cannot be read";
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
                                struct vx_segment *segment, unsigned *segments)
{
    (void)ctx;
    uint64_t count = 0;
    static struct vx_segment found[PORT_PAGES];
    if (vx_mem_create(pages, VX_MEM_EAGER, 0, memory) != VX_OK)
        return PORT_ERROR_BUDGET;
    if (vx_stream_attach(blk.drv.stream, *memory, 0, pages, VX_MAP_READ | VX_MAP_WRITE, found,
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
                            unsigned segments, uint32_t pages)
{
    (void)ctx;
    (void)segments;
    (void)vx_stream_detach(blk.drv.stream, segment[0].address, pages);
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
    blk.slot[n].io = io;
    if (!virtq_add(&blk.queue, segment, count, &blk.slot[n])) {
        blk.slot[n].io = nullptr;
        return false;
    }
    virtq_kick(&blk.hw, &blk.queue);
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

static const struct port_host_ops host = {port_info_of, port_allocate_of, port_release_of,
                                          port_issue_of, nullptr};

static void interrupted(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    // Ack before the ring is read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(blk.drv.line, 1);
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
    if (blk.queue.broken || virtio_needs_reset(&blk.hw))
        vx_exits(1, "virtio-blk: the device has failed");
    while (blk.waits && submit(blk.waiting[blk.first])) {
        blk.first = (blk.first + 1) % SLOTS;
        blk.waits--;
    }
}

static void kicked(void *ctx, uint64_t bits)
{
    (void)bits;
    port_poll(&blk.port, (unsigned)(uintptr_t)ctx);
}

static void watch(void *ctx, unsigned client, struct handle kick)
{
    (void)ctx;
    // Level-watched: port_poll takes the bits.
    blk.kick[client] = dispatch_add(&blk.loop, kick, PORT_DONE, kicked, (void *)(uintptr_t)client);
}

static void unwatch(void *ctx, unsigned client)
{
    (void)ctx;
    if (blk.kick[client] >= 0)
        dispatch_remove(&blk.loop, blk.kick[client]);
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "sectors=%llu readonly=%u confined=%u\n", (unsigned long long)blk.sectors,
                    blk.features & F_RO ? 1u : 0u, blk.drv.confined ? 1u : 0u);
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    const char *why = probe();
    if (why) {
        vx_print("virtio-blk: %s", why);
        vx_exits(DRV_EXIT_CANNOT, why);
    }
    vx_print("virtio-blk: %llu sectors%s", (unsigned long long)blk.sectors,
             blk.drv.confined ? ", confined" : "");
    // The test disk says what it is in its first bytes.
    if (!memcmp(blk.data.at, "VECTRA-DISK", 11)) {
        vx_print("vx-check: virtio-blk.read pass");
        if (blk.drv.confined)
            provoke();
    }

    if (dispatch_init(&blk.loop, &(struct dispatch_config){}) != VX_OK)
        vx_exits(1, "virtio-blk: no dispatcher");
    blk.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!endpoint.value || !blk.tree ||
        !nodetree_add_text(nodetree_root(blk.tree), "status", status, nullptr, nullptr) ||
        nodeserve_start(&blk.serve, &(struct nodeserve_config){.self = vx_self(),
                                                               .endpoint = endpoint,
                                                               .tree = blk.tree,
                                                               .dispatcher = &blk.loop}) != VX_OK)
        vx_exits(1, "virtio-blk: cannot serve");
    if (blk.drv.port.value) {
        if (drv_page(&blk.drv, VX_MAP_READ | VX_MAP_WRITE, &blk.slots) != VX_OK)
            vx_exits(1, "virtio-blk: no memory for requests");
        port_server_init(&blk.port, vx_self(), blk.drv.port, &host);
        blk.port.watch = watch;
        blk.port.unwatch = unwatch;
        vx_close(&blk.wait);
        if (dispatch_server(&blk.loop, &blk.port.carriage) < 0 ||
            dispatch_add(&blk.loop, blk.drv.line, 1, interrupted, nullptr) < 0)
            vx_exits(1, "virtio-blk: cannot serve its class");
    }
    if (blk.drv.ready.value)
        (void)vx_signal_raise(blk.drv.ready, 1);
    dispatch_run(&blk.loop);
    vx_exits(1, "virtio-blk: the loop ended");
}
