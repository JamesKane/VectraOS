// SPDX-License-Identifier: BSD-2-Clause
// Virtio network card (virtio 1.2 §5.1). Frames are sent and received by port
// sessions (drivers §3.9, §3.10): op 1 receive, completed by the next frame with
// its length; op 2 transmit, completed when the device has taken it. info: the
// MAC address, the longest frame, link up.
//
// A receive posted to a virtio queue cannot be withdrawn, so the device is
// given the driver's own buffers and a frame is copied to who waits for one.
#include <dispatch/dispatch.h>
#include <drvvirtio/drvvirtio.h>
#include <nodeserve/nodeserve.h>
#include <port/kit.h>
#include <rt/string.h>
#include <urt/startup.h>

#define F_MAC (UINT64_C(1) << 5)
#define F_STATUS (UINT64_C(1) << 16)

#define OP_RECEIVE 1u
#define OP_TRANSMIT 2u

#define QUEUE_RX 0u
#define QUEUE_TX 1u
#define HEADER 12u // struct virtio_net_hdr with VERSION_1: all zero, both ways
#define FRAME_MIN 60u
#define FRAME_MAX 1514u
#define RECEIVES 16u // the driver's own, two to a page
#define RECEIVE_BYTES 2048u
#define SENDS 32u
#define SLOTS (PORT_CLIENTS * PORT_DEPTH)

static struct {
    struct drv drv;
    struct drv_virtio dev;
    struct virtq rx, tx;
    struct drv_page rings[2], receive[RECEIVES / 2], header;
    uint64_t features;
    uint8_t mac[6];
    struct port_server port;
    struct port_io *sending[SENDS]; // at the device
    struct port_io *waiting[SLOTS]; // to send, oldest first
    unsigned first, waits;
    struct port_io *posted[SLOTS]; // receives, waiting for a frame
    uint64_t received, sent, dropped;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    int kick[PORT_CLIENTS];
} net;

static uint8_t *receive_at(unsigned i)
{
    return net.receive[i / 2].at + (i % 2) * RECEIVE_BYTES;
}

static void give(unsigned i)
{
    uint64_t at = net.receive[i / 2].address + (i % 2) * RECEIVE_BYTES;
    struct virtq_segment s = {at, HEADER + FRAME_MAX, true};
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
    *b = FRAME_MAX;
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
    if (vx_stream_attach(net.drv.stream, *memory, 0, pages, VX_MAP_READ | VX_MAP_WRITE, found,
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
    (void)vx_stream_detach(net.drv.stream, segment[0].address, pages);
    (void)vx_unmap(vx_self(), (uint64_t)(uintptr_t)at, (uint64_t)pages * VX_PAGE_SIZE);
    vx_close(&memory);
}

// False: no room in the queue yet.
static bool transmit(struct port_io *io)
{
    unsigned n = 0;
    while (n < SENDS && net.sending[n])
        n++;
    if (n == SENDS || net.tx.free_count < io->segments + 1u)
        return false;
    struct virtq_segment s[PORT_PAGES + 1];
    s[0] = (struct virtq_segment){net.header.address, HEADER, false};
    for (unsigned i = 0; i < io->segments; i++)
        s[i + 1] =
            (struct virtq_segment){io->segment[i].address, (uint32_t)io->segment[i].length, false};
    net.sending[n] = io;
    if (!virtq_add(&net.tx, s, io->segments + 1, &net.sending[n])) {
        net.sending[n] = nullptr;
        return false;
    }
    virtq_kick(&net.dev.hw, &net.tx);
    return true;
}

static void port_issue_of(void *ctx, struct port_io *io)
{
    (void)ctx;
    if (io->op == OP_RECEIVE && io->length >= FRAME_MAX) {
        unsigned n = 0;
        while (net.posted[n])
            n++;
        net.posted[n] = io;
    } else if (io->op == OP_TRANSMIT && io->length >= FRAME_MIN && io->length <= FRAME_MAX) {
        if (net.waits || !transmit(io))
            net.waiting[(net.first + net.waits++) % SLOTS] = io;
    } else {
        bool known = io->op == OP_RECEIVE || io->op == OP_TRANSMIT;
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

static void interrupted(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    // Ack before the rings are read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(net.drv.line, 1);
    uint32_t written;
    void *done;
    for (unsigned turn = 0; turn < 4 * RECEIVES && (done = virtq_done(&net.rx, &written)); turn++) {
        unsigned i = (unsigned)(uintptr_t)done - 1;
        // Stations pad to the shortest frame; a runt is not passed up.
        if (written >= HEADER + 14)
            deliver(receive_at(i) + HEADER, written - HEADER);
        give(i);
    }
    struct port_io **sent;
    while ((sent = virtq_done(&net.tx, &written)) && *sent) {
        struct port_io *io = *sent;
        *sent = nullptr;
        net.sent++;
        port_complete(&net.port, io, 0, io->length);
    }
    if (net.rx.broken || net.tx.broken || virtio_needs_reset(&net.dev.hw))
        vx_exits(1, "virtio-net: the device has failed");
    while (net.waits && transmit(net.waiting[net.first])) {
        net.first = (net.first + 1) % SLOTS;
        net.waits--;
    }
}

static void kicked(void *ctx, uint64_t bits)
{
    (void)bits;
    port_poll(&net.port, (unsigned)(uintptr_t)ctx);
}

static void watch(void *ctx, unsigned client, struct handle kick)
{
    (void)ctx;
    net.kick[client] = dispatch_add(&net.loop, kick, PORT_DONE, kicked, (void *)(uintptr_t)client);
}

static void unwatch(void *ctx, unsigned client)
{
    (void)ctx;
    if (net.kick[client] >= 0)
        dispatch_remove(&net.loop, net.kick[client]);
}

// ---- the device ----

static const char *bring_up(void)
{
    uint64_t required =
        VIRTIO_F_VERSION_1 | F_MAC | (net.drv.confined ? VIRTIO_F_ACCESS_PLATFORM : 0);
    if (virtio_negotiate(&net.dev.hw, required, F_STATUS | VIRTIO_F_ACCESS_PLATFORM,
                         &net.features) != VIRTIO_OK)
        return "it offers no features this driver can use";
    if (virtq_setup(&net.dev.hw, &net.rx, QUEUE_RX, net.rings[0].at, net.rings[0].address, 0) !=
            VIRTIO_OK ||
        virtq_setup(&net.dev.hw, &net.tx, QUEUE_TX, net.rings[1].at, net.rings[1].address, 0) !=
            VIRTIO_OK)
        return "no queues";
    uint32_t low = virtio_config32(&net.dev.hw, 0), high = virtio_config32(&net.dev.hw, 4);
    for (unsigned i = 0; i < 6; i++)
        net.mac[i] = (uint8_t)(i < 4 ? low >> (8 * i) : high >> (8 * (i - 4)));
    virtio_ready(&net.dev.hw);
    for (unsigned i = 0; i < RECEIVES; i++)
        give(i);
    return nullptr;
}

static const char *probe(void)
{
    if (!drv_start(&net.drv))
        return "the grant is not whole";
    if (!drv_virtio_start(&net.dev, &net.drv))
        return "no modern virtio registers";
    for (unsigned i = 0; i < 2; i++) {
        if (drv_page(&net.drv, VX_MAP_READ | VX_MAP_WRITE, &net.rings[i]) != VX_OK)
            return "no memory for its queues";
    }
    for (unsigned i = 0; i < RECEIVES / 2; i++) {
        if (drv_page(&net.drv, VX_MAP_READ | VX_MAP_WRITE, &net.receive[i]) != VX_OK)
            return "no memory to receive in";
    }
    // Never written: the header of every frame sent.
    if (drv_page(&net.drv, VX_MAP_READ, &net.header) != VX_OK)
        return "no memory for a header";
    return bring_up();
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
                    net.drv.confined ? 1u : 0u);
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    if (dispatch_init(&net.loop, &(struct dispatch_config){}) != VX_OK)
        vx_exits(1, "virtio-net: no dispatcher");
    const char *why = probe();
    if (why) {
        vx_print("virtio-net: %s", why);
        vx_exits(DRV_EXIT_CANNOT, why);
    }
    vx_print("virtio-net: link %s%s", link_up() ? "up" : "down",
             net.drv.confined ? ", confined" : "");
    net.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!endpoint.value || !net.tree ||
        !nodetree_add_text(nodetree_root(net.tree), "status", status, nullptr, nullptr) ||
        nodeserve_start(&net.serve, &(struct nodeserve_config){.self = vx_self(),
                                                               .endpoint = endpoint,
                                                               .tree = net.tree,
                                                               .dispatcher = &net.loop}) != VX_OK)
        vx_exits(1, "virtio-net: cannot serve");
    if (!net.drv.port.value)
        vx_exits(DRV_EXIT_CANNOT, "virtio-net: no endpoint for its class");
    port_server_init(&net.port, vx_self(), net.drv.port, &host);
    net.port.watch = watch;
    net.port.unwatch = unwatch;
    if (dispatch_server(&net.loop, &net.port.carriage) < 0 ||
        dispatch_add(&net.loop, net.drv.line, 1, interrupted, nullptr) < 0)
        vx_exits(1, "virtio-net: cannot serve its class");
    if (net.drv.ready.value)
        (void)vx_signal_raise(net.drv.ready, 1);
    dispatch_run(&net.loop);
    vx_exits(1, "virtio-net: the loop ended");
}
