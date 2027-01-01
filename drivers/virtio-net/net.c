// SPDX-License-Identifier: BSD-2-Clause
// Virtio network card (virtio 1.2 §5.1). Frames are sent and received by port
// sessions (drivers §3.9, §3.10): op 1 receive, completed by the next frame with
// its length; op 2 transmit, completed when the device has taken it. info: the
// MAC address, the longest frame, link up.
//
// A receive posted to a virtio queue cannot be withdrawn, so the device is
// given the driver's own buffers and a frame is copied to who waits for one.
#include <drvclass/net.h>
#include <drvclass/queue.h>
#include <drvhost/drvhost.h>
#include <drvvirtio/drvvirtio.h>
#include <rt/string.h>

#define F_MAC (UINT64_C(1) << 5)
#define F_STATUS (UINT64_C(1) << 16)

#define QUEUE_RX 0u
#define QUEUE_TX 1u
#define HEADER 12u   // struct virtio_net_hdr with VERSION_1: all zero, both ways
#define RECEIVES 16u // the driver's own, two to a page
#define RECEIVE_BYTES 2048u
#define SENDS 32u
#define SLOTS (PORT_CLIENTS * PORT_DEPTH)

static bool astray; // a test: the next frame's DMA goes somewhere it may not

static struct {
    struct drv *drv;
    struct drv_virtio dev;
    struct virtq rx, tx;
    struct drv_page rings[2], receive[RECEIVES / 2], header;
    uint64_t features;
    uint8_t mac[6];
    struct port_server port;
    struct drvq q;                 // frames to send
    struct port_io *posted[SLOTS]; // receives, waiting for a frame
    uint64_t received, sent, dropped;
} net;

static uint8_t *receive_at(unsigned i)
{
    return net.receive[i / 2].at + (i % 2) * RECEIVE_BYTES;
}

static void give(unsigned i)
{
    uint64_t at = net.receive[i / 2].address + (i % 2) * RECEIVE_BYTES;
    struct virtq_segment s = {at, HEADER + NET_FRAME_MAX, true};
    // The cookie is the buffer's number, from 1.
    (void)virtq_add(&net.rx, &s, 1, (void *)(uintptr_t)(i + 1));
    virtq_kick(&net.dev.hw, &net.rx);
}

static bool link_up(void)
{
    // status is after the MAC in the device's registers.
    return !(net.features & F_STATUS) || virtio_config32(&net.dev.hw, 4) >> 16 & 1;
}

// ---- port sessions ----

static void port_info_of(void *ctx, uint64_t *a, uint64_t *b, uint64_t *c)
{
    (void)ctx;
    *a = 0;
    for (unsigned i = 0; i < 6; i++)
        *a |= (uint64_t)net.mac[i] << (8 * i);
    *b = NET_FRAME_MAX;
    *c = link_up();
}

static int32_t port_allocate_of(void *ctx, uint32_t pages, struct handle *memory,
                                struct vx_segment *segment, unsigned *segments, uint8_t **at)
{
    (void)ctx;
    uint64_t count = 0, address = 0, bytes = (uint64_t)pages * VX_PAGE_SIZE;
    static struct vx_segment found[PORT_PAGES];
    if (vx_mem_create(pages, VX_MEM_EAGER, 0, memory) != VX_OK)
        return PORT_ERROR_BUDGET;
    if (vx_map(vx_self(), *memory, 0, bytes, 0, VX_MAP_READ | VX_MAP_WRITE, &address) != VX_OK) {
        vx_close(memory);
        return PORT_ERROR_BUDGET;
    }
    if (vx_stream_attach(net.drv->stream, *memory, 0, pages, VX_MAP_READ | VX_MAP_WRITE, found,
                         &count) != VX_OK ||
        !count || count > PORT_PAGES) {
        (void)vx_unmap(vx_self(), address, bytes);
        vx_close(memory);
        return PORT_ERROR_BUDGET;
    }
    memcpy(segment, found, count * sizeof *found);
    *segments = (unsigned)count;
    *at = (uint8_t *)(uintptr_t)address;
    return 0;
}

static void port_release_of(void *ctx, struct handle memory, const struct vx_segment *segment,
                            unsigned segments, uint32_t pages, uint8_t *at)
{
    (void)ctx;
    (void)segments;
    (void)vx_stream_detach(net.drv->stream, segment[0].address, pages);
    (void)vx_unmap(vx_self(), (uint64_t)(uintptr_t)at, (uint64_t)pages * VX_PAGE_SIZE);
    vx_close(&memory);
}

// False: no room in the queue yet.
static bool transmit(void *ctx, unsigned n, struct port_io *io)
{
    (void)ctx;
    if (net.tx.free_count < io->segments + 1u)
        return false;
    struct virtq_segment s[PORT_PAGES + 1];
    s[0] = (struct virtq_segment){net.header.address, HEADER, false};
    for (unsigned i = 0; i < io->segments; i++)
        s[i + 1] =
            (struct virtq_segment){io->segment[i].address, (uint32_t)io->segment[i].length, false};
    // A gigabyte outside every attach.
    if (astray)
        s[1].address += UINT64_C(1) << 30;
    astray = false;
    // The cookie is the slot's number, from 1.
    if (!virtq_add(&net.tx, s, io->segments + 1, (void *)(uintptr_t)(n + 1)))
        return false;
    virtq_kick(&net.dev.hw, &net.tx);
    return true;
}

static void complete(void *ctx, struct port_io *io, int32_t status, uint32_t count)
{
    (void)ctx;
    port_complete(&net.port, io, status, count);
}

static const char *bring_up(void);

static bool stop(void *ctx)
{
    (void)ctx;
    if (virtio_reset(&net.dev.hw) != VIRTIO_OK)
        return false;
    // What it faulted on is this reset's: one left behind would cause another.
    struct vx_stream_fault fault[4];
    uint64_t n = 1;
    for (unsigned turn = 0; n && turn < 16; turn++)
        if (vx_stream_faults(net.drv->stream, fault, 4, &n) != VX_OK)
            break;
    return true;
}

static bool start(void *ctx)
{
    (void)ctx;
    return !bring_up();
}

static uint64_t now(void *ctx)
{
    (void)ctx;
    return drv_now();
}

static const struct drvq_ops queue_ops = {transmit, complete, stop, start, now, nullptr};

static void port_issue_of(void *ctx, struct port_io *io)
{
    (void)ctx;
    if (io->op == NET_OP_RECEIVE && io->length >= NET_FRAME_MAX) {
        unsigned n = 0;
        while (net.posted[n])
            n++;
        net.posted[n] = io;
    } else if (io->op == NET_OP_TRANSMIT && io->length >= NET_FRAME_MIN &&
               io->length <= NET_FRAME_MAX) {
        drvq_give(&net.q, io);
    } else {
        bool known = io->op == NET_OP_RECEIVE || io->op == NET_OP_TRANSMIT;
        port_complete(&net.port, io, known ? PORT_ERROR_INVALID : PORT_ERROR_UNSUPPORTED, 0);
    }
}

// Receives are the driver's to hold, and end with their client. What waits to be
// sent goes out: it is soon done.
static void port_cancel_of(void *ctx, unsigned client)
{
    (void)ctx;
    for (unsigned i = 0; i < SLOTS; i++) {
        struct port_io *io = net.posted[i];
        if (io && io->client == client) {
            net.posted[i] = nullptr;
            port_complete(&net.port, io, PORT_ERROR_ABORTED, 0);
        }
    }
}

static const struct port_host_ops host = {port_info_of,  port_allocate_of, port_release_of,
                                          port_issue_of, port_cancel_of,   nullptr};

// One frame, to every client that waits for one; dropped if none does.
static void deliver(const uint8_t *frame, uint32_t length)
{
    bool taken = false;
    uint32_t given = 0; // one receive a client
    for (unsigned i = 0; i < SLOTS; i++) {
        struct port_io *io = net.posted[i];
        if (!io || given >> io->client & 1)
            continue;
        given |= 1u << io->client;
        net.posted[i] = nullptr;
        memcpy(io->at, frame, length);
        port_complete(&net.port, io, 0, length);
        taken = true;
    }
    if (taken)
        net.received++;
    else
        net.dropped++;
}

static void after_reset(bool going)
{
    if (!going)
        vx_exits(1, "virtio-net: the device keeps failing");
    vx_print("virtio-net: reset");
}

static uint64_t deadline(void)
{
    return drvq_deadline(&net.q);
}

static void expired(void)
{
    bool reset;
    bool going = drvq_expire(&net.q, &reset);
    if (reset)
        after_reset(going);
}

static void interrupted(void)
{
    // Ack before the rings are read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(net.drv->line, 1);
    struct vx_stream_fault fault[4];
    uint64_t faults = 0;
    if (vx_stream_faults(net.drv->stream, fault, 4, &faults) == VX_OK && faults) {
        drv_say_faults("virtio-net", fault, faults);
        after_reset(drvq_reset(&net.q, PORT_ERROR_IO));
        return;
    }
    uint32_t written;
    void *done;
    for (unsigned turn = 0; turn < 4 * RECEIVES && (done = virtq_done(&net.rx, &written)); turn++) {
        unsigned i = (unsigned)(uintptr_t)done - 1;
        // Stations pad to the shortest frame; a runt is not passed up.
        if (written >= HEADER + 14)
            deliver(receive_at(i) + HEADER, written - HEADER);
        give(i);
    }
    while ((done = virtq_done(&net.tx, &written))) {
        struct port_io *io = drvq_take(&net.q, (unsigned)(uintptr_t)done - 1);
        if (!io)
            break;
        net.sent++;
        port_complete(&net.port, io, 0, io->length);
    }
    if (net.rx.broken || net.tx.broken || virtio_needs_reset(&net.dev.hw))
        vx_exits(1, "virtio-net: the device has failed");
    drvq_feed(&net.q);
}

// ---- the device ----

static const char *bring_up(void)
{
    uint64_t required =
        VIRTIO_F_VERSION_1 | F_MAC | (net.drv->confined ? VIRTIO_F_ACCESS_PLATFORM : 0);
    // Also how a device is taken back: reset, it holds no address of a queue.
    if (virtio_negotiate(&net.dev.hw, required, F_STATUS | VIRTIO_F_ACCESS_PLATFORM,
                         &net.features) != VIRTIO_OK)
        return "it offers no features this driver can use";
    for (unsigned i = 0; i < 2; i++)
        memset(net.rings[i].at, 0, VIRTQ_BYTES);
    if (virtq_setup(&net.dev.hw, &net.rx, QUEUE_RX, net.rings[0].at, net.rings[0].address, 0) !=
            VIRTIO_OK ||
        virtq_setup(&net.dev.hw, &net.tx, QUEUE_TX, net.rings[1].at, net.rings[1].address, 0) !=
            VIRTIO_OK)
        return "no queues";
    uint32_t low = virtio_config32(&net.dev.hw, 0), high = virtio_config32(&net.dev.hw, 4);
    for (unsigned i = 0; i < 6; i++)
        net.mac[i] = (uint8_t)(i < 4 ? low >> (8 * i) : high >> (8 * (i - 4)));
    if (net.tx.size < PORT_PAGES + 1)
        return "its queue is too small";
    virtio_ready(&net.dev.hw);
    for (unsigned i = 0; i < RECEIVES; i++)
        give(i);
    return nullptr;
}

static const char *probe(struct drv *d)
{
    net.drv = d;
    if (!drv_virtio_start(&net.dev, net.drv))
        return "no modern virtio registers";
    for (unsigned i = 0; i < 2; i++) {
        if (drv_page(net.drv, VX_MAP_READ | VX_MAP_WRITE, &net.rings[i]) != VX_OK)
            return "no memory for its queues";
    }
    for (unsigned i = 0; i < RECEIVES / 2; i++) {
        if (drv_page(net.drv, VX_MAP_READ | VX_MAP_WRITE, &net.receive[i]) != VX_OK)
            return "no memory to receive in";
    }
    // Never written: the header of every frame sent.
    if (drv_page(net.drv, VX_MAP_READ, &net.header) != VX_OK)
        return "no memory for a header";
    drvq_init(&net.q, &queue_ops, SENDS, NET_SEND_NS, 0);
    const char *why = bring_up();
    if (!why)
        vx_print("virtio-net: link %s%s", link_up() ? "up" : "down",
                 d->confined ? ", confined" : "");
    return why;
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out,
                    "mac=%02x:%02x:%02x:%02x:%02x:%02x link=%u received=%llu sent=%llu "
                    "dropped=%llu confined=%u\n",
                    net.mac[0], net.mac[1], net.mac[2], net.mac[3], net.mac[4], net.mac[5],
                    link_up() ? 1u : 0u, (unsigned long long)net.received,
                    (unsigned long long)net.sent, (unsigned long long)net.dropped,
                    net.drv->confined ? 1u : 0u);
}

static bool quiesce(void)
{
    return virtio_reset(&net.dev.hw) == VIRTIO_OK;
}

static void stray(void)
{
    astray = true;
}

int vx_main(void)
{
    static const struct driver driver = {.name = "virtio-net",
                                         .probe = probe,
                                         .status = status,
                                         .interrupted = interrupted,
                                         .quiesce = quiesce,
                                         .deadline = deadline,
                                         .expired = expired,
                                         .stray = stray,
                                         .port = &net.port,
                                         .host = &host};
    drv_run(&driver);
}
