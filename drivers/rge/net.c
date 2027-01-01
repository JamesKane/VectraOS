// SPDX-License-Identifier: BSD-2-Clause
// Realtek RTL8126 5 GbE (M6-3; drivers §6.2), in the net class (drvclass/net.h).
// One device, one owner: an instance takes the chip from whatever state it is
// in (chip.c), and is restarted like any driver.
//
// A ring's descriptor is the chip's from the write that sets OWN to the read
// that finds it clear. What the chip writes back is not trusted: a received
// length is checked before a byte is read, and only OWN and the error bit are
// read of a frame sent.
//
// Receive: every descriptor always holds one of the driver's own buffers; a
// frame is copied to who waits for one. Transmit: the chip reads the frame from
// the client's buffer, which is its until the completion. With the link down a
// frame is not given to the chip at all: there is no wire, and one it never
// took would be a reset.
#include <drvclass/net.h>
#include <drvclass/queue.h>
#include <drvhost/drvhost.h>
#include <rt/string.h>
#include "rge.h"

#define RX_RING 128u // a page of 32-byte descriptors
#define TX_RING 128u
static_assert(RX_RING * sizeof(struct rge_desc) == VX_PAGE_SIZE);
#define SENDS 32u
#define SLOTS (PORT_CLIENTS * PORT_DEPTH)
#define LINK_POLL_NS UINT64_C(1000000000) // while down and watched
#define SERVE_TURNS 16                    // of one interrupt's causes
#define FCS 4u

static struct {
    struct drv *drv;
    struct rge_chip chip;
    struct drv_page rx_ring, tx_ring, receive[RX_RING / 2];
    uint8_t mac[6];
    unsigned speed; // of the link, Mb/s; 0: down
    unsigned rx_next;
    unsigned tx_next, tx_done, tx_busy; // busy: descriptors at the chip
    struct {
        unsigned slot, count;
    } tx[TX_RING]; // by a frame's first descriptor
    struct port_server port;
    struct drvq q;                       // frames to send
    struct port_io *posted[SLOTS];       // receives, waiting for a frame
    struct port_io *watch[PORT_CLIENTS]; // link requests
    uint64_t poll_at;                    // look again then; 0: no need
    bool quiet;                          // quiesced: the chip is not started, unmasked or fed again
    bool stray;                          // a test: the next frame's DMA goes astray
    uint64_t received, sent, dropped, errors, interrupts;
} rge;

static void barrier(void)
{
#if defined(__aarch64__)
    __asm__ volatile("dmb osh" ::: "memory");
#else
    __asm__ volatile("mfence" ::: "memory");
#endif
}

// ---- the rings ----

static struct rge_desc *rx_desc(unsigned i)
{
    return (struct rge_desc *)(void *)rge.rx_ring.at + i;
}

static struct rge_desc *tx_desc(unsigned i)
{
    return (struct rge_desc *)(void *)rge.tx_ring.at + i;
}

static uint8_t *receive_at(unsigned i)
{
    return rge.receive[i / 2].at + (i % 2) * RGE_RX_BYTES;
}

// Gives receive descriptor i and its buffer to the chip.
static void give(unsigned i)
{
    struct rge_desc *d = rx_desc(i);
    uint64_t at = rge.receive[i / 2].address + (i % 2) * RGE_RX_BYTES;
    d->word[4] = (uint32_t)at;
    d->word[5] = (uint32_t)(at >> 32);
    d->word[6] = 0;
    barrier(); // the address before the word that gives it
    d->word[7] = RGE_DESC_OWN | (i == RX_RING - 1 ? RGE_DESC_EOR : 0) | RGE_RX_BYTES;
}

// With the chip stopped: both rings as it will first read them.
static void rings_reset(void)
{
    memset(rge.rx_ring.at, 0, VX_PAGE_SIZE);
    memset(rge.tx_ring.at, 0, VX_PAGE_SIZE);
    for (unsigned i = 0; i < RX_RING; i++)
        give(i);
    tx_desc(TX_RING - 1)->word[0] = RGE_DESC_EOR;
    rge.rx_next = 0;
    rge.tx_next = rge.tx_done = rge.tx_busy = 0;
    barrier();
}

// ---- the link ----

static void link_said(void)
{
    uint64_t up = rge.speed != 0;
    for (unsigned i = 0; i < PORT_CLIENTS; i++) {
        struct port_io *io = rge.watch[i];
        if (io && io->offset != up) {
            rge.watch[i] = nullptr;
            port_complete(&rge.port, io, 0, (uint32_t)up);
        }
    }
}

static void check_link(void)
{
    unsigned speed = rge_link(&rge.chip);
    if (speed == rge.speed)
        return;
    rge.speed = speed;
    if (speed)
        vx_print("rge: link up, %u Mb/s", speed);
    else
        vx_print("rge: link down");
    link_said();
}

// ---- port sessions ----

static void port_info_of(void *ctx, uint64_t *a, uint64_t *b, uint64_t *c)
{
    (void)ctx;
    check_link();
    *a = 0;
    for (unsigned i = 0; i < 6; i++)
        *a |= (uint64_t)rge.mac[i] << (8 * i);
    *b = NET_FRAME_MAX;
    *c = rge.speed != 0;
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
    // The chip only reads a client's buffer.
    if (vx_stream_attach(rge.drv->stream, *memory, 0, pages, VX_MAP_READ, found, &count) != VX_OK ||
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
    (void)vx_stream_detach(rge.drv->stream, segment[0].address, pages);
    (void)vx_unmap(vx_self(), (uint64_t)(uintptr_t)at, (uint64_t)pages * VX_PAGE_SIZE);
    vx_close(&memory);
}

static void complete(void *ctx, struct port_io *io, int32_t status, uint32_t count)
{
    (void)ctx;
    port_complete(&rge.port, io, status, count);
}

// False: no room in the ring yet.
static bool transmit(void *ctx, unsigned n, struct port_io *io)
{
    (void)ctx;
    if (rge.quiet)
        return false;
    if (!rge.speed) {
        (void)drvq_take(&rge.q, n);
        rge.dropped++;
        port_complete(&rge.port, io, 0, io->length);
        return true;
    }
    if (io->segments > TX_RING - rge.tx_busy)
        return false;
    unsigned first = rge.tx_next;
    // The frame's first descriptor is given last, when the rest are the chip's.
    for (unsigned k = io->segments; k-- > 0;) {
        unsigned i = (first + k) % TX_RING;
        struct rge_desc *d = tx_desc(i);
        d->word[1] = 0;
        uint64_t address = io->segment[k].address;
        // A test: the frame read 256 GiB away, outside every attach.
        if (rge.stray)
            address += UINT64_C(1) << 38;
        rge.stray = false;
        d->word[2] = (uint32_t)address;
        d->word[3] = (uint32_t)(address >> 32);
        uint32_t command = RGE_DESC_OWN | (uint32_t)io->segment[k].length |
                           (i == TX_RING - 1 ? RGE_DESC_EOR : 0) | (k == 0 ? RGE_DESC_SOF : 0) |
                           (k == io->segments - 1 ? RGE_DESC_EOF : 0);
        barrier();
        d->word[0] = command;
    }
    rge.tx[first].slot = n;
    rge.tx[first].count = io->segments;
    rge.tx_next = (first + io->segments) % TX_RING;
    rge.tx_busy += io->segments;
    barrier(); // the descriptors before the chip is told
    rge_write(&rge.chip, RGE_TXSTART, 2, 1);
    return true;
}

// Frames the chip is done with, oldest first.
static void sent_frames(void)
{
    while (rge.tx_busy) {
        unsigned first = rge.tx_done, count = rge.tx[first].count;
        uint32_t status = tx_desc((first + count - 1) % TX_RING)->word[0];
        if (status & RGE_DESC_OWN)
            break;
        barrier();
        rge.tx_done = (first + count) % TX_RING;
        rge.tx_busy -= count;
        struct port_io *io = drvq_take(&rge.q, rge.tx[first].slot);
        if (!io)
            continue;
        if (status & RGE_DESC_TXERR) {
            rge.errors++;
            port_complete(&rge.port, io, PORT_ERROR_IO, 0);
        } else {
            rge.sent++;
            port_complete(&rge.port, io, 0, io->length);
        }
    }
}

// One frame, to every client that waits for one; dropped if none does.
static void deliver(const uint8_t *frame, uint32_t length)
{
    bool taken = false;
    uint32_t given = 0; // one receive a client
    for (unsigned i = 0; i < SLOTS; i++) {
        struct port_io *io = rge.posted[i];
        if (!io || given >> io->client & 1)
            continue;
        given |= 1u << io->client;
        rge.posted[i] = nullptr;
        memcpy(io->at, frame, length);
        port_complete(&rge.port, io, 0, length);
        taken = true;
    }
    if (taken)
        rge.received++;
    else
        rge.dropped++;
}

static void received_frames(void)
{
    for (unsigned turn = 0; turn < RX_RING; turn++) {
        unsigned i = rge.rx_next;
        uint32_t status = rx_desc(i)->word[7];
        if (status & RGE_DESC_OWN)
            break;
        barrier(); // the frame after the word that covers it
        uint32_t length = status & RGE_DESC_LENGTH;
        uint32_t whole = RGE_DESC_RXSOF | RGE_DESC_RXEOF;
        // One descriptor, without error, an Ethernet header at least.
        if ((status & whole) == whole && !(status & RGE_DESC_RXERR) && length >= 14 + FCS &&
            length <= NET_FRAME_MAX + FCS)
            deliver(receive_at(i), length - FCS);
        else
            rge.errors++;
        give(i);
        rge.rx_next = (i + 1) % RX_RING;
    }
}

// ---- reset ----

static bool stop(void *ctx)
{
    (void)ctx;
    if (!rge_stop(&rge.chip))
        return false;
    // What it faulted on is this reset's: one left behind would cause another.
    struct vx_stream_fault fault[4];
    uint64_t n = 1;
    for (unsigned turn = 0; n && turn < 16; turn++)
        if (vx_stream_faults(rge.drv->stream, fault, 4, &n) != VX_OK)
            break;
    return true;
}

static const char *bring_up(void)
{
    if (rge.quiet)
        return "it is quiesced";
    // Stopped before the rings are rewritten: it may be running over them.
    if (!rge_stop(&rge.chip))
        return "its reset does not end";
    rings_reset();
    const char *why = rge_start(&rge.chip, rge.mac, rge.rx_ring.address, rge.tx_ring.address);
    if (!why)
        check_link();
    return why;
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
        while (rge.posted[n])
            n++;
        rge.posted[n] = io;
    } else if (io->op == NET_OP_TRANSMIT && io->length >= NET_FRAME_MIN &&
               io->length <= NET_FRAME_MAX) {
        drvq_give(&rge.q, io);
    } else if (io->op == NET_OP_LINK && !io->length && io->offset <= 1 && !rge.watch[io->client]) {
        rge.watch[io->client] = io;
        check_link();
        link_said();
    } else {
        bool known = io->op == NET_OP_RECEIVE || io->op == NET_OP_TRANSMIT || io->op == NET_OP_LINK;
        port_complete(&rge.port, io, known ? PORT_ERROR_INVALID : PORT_ERROR_UNSUPPORTED, 0);
    }
}

// Receives and link requests are the driver's to hold, and end with their
// client. What waits to be sent goes out: it is soon done.
static void port_cancel_of(void *ctx, unsigned client)
{
    (void)ctx;
    for (unsigned i = 0; i < SLOTS; i++) {
        struct port_io *io = rge.posted[i];
        if (io && io->client == client) {
            rge.posted[i] = nullptr;
            port_complete(&rge.port, io, PORT_ERROR_ABORTED, 0);
        }
    }
    struct port_io *io = rge.watch[client];
    if (io) {
        rge.watch[client] = nullptr;
        port_complete(&rge.port, io, PORT_ERROR_ABORTED, 0);
    }
}

static const struct port_host_ops host = {port_info_of,  port_allocate_of, port_release_of,
                                          port_issue_of, port_cancel_of,   nullptr};

// ---- interrupts and time ----

static void after_reset(bool going)
{
    if (!going)
        vx_exits(1, "rge: the device keeps failing");
    vx_print("rge: reset");
}

// The causes latched, masked and acknowledged.
static uint32_t take_causes(void)
{
    rge_write(&rge.chip, RGE_IMR, 4, 0);
    uint32_t causes = rge_read(&rge.chip, RGE_ISR, 4);
    if (causes == 0xffffffffu)
        vx_exits(1, "rge: the chip has left the bus");
    if (causes)
        rge_write(&rge.chip, RGE_ISR, 4, causes);
    return causes;
}

// Serves what the chip has latched, and opens its mask. What is latched when
// the mask opens may send no message: it is served here, and after some turns
// by the timer, so that a busy chip does not hold the loop.
static void serve_chip(void)
{
    if (rge.quiet)
        return;
    uint32_t causes = take_causes();
    for (unsigned turn = 0;; turn++) {
        if (causes & RGE_ISR_SYSTEM_ERR) {
            after_reset(drvq_reset(&rge.q, PORT_ERROR_IO));
            return;
        }
        check_link();
        received_frames();
        sent_frames();
        drvq_feed(&rge.q);
        rge_write(&rge.chip, RGE_IMR, 4, RGE_INTRS);
        if (!(rge_read(&rge.chip, RGE_ISR, 4) & RGE_INTRS))
            return;
        if (turn == SERVE_TURNS) {
            rge.poll_at = drv_now();
            return;
        }
        causes = take_causes();
    }
}

static void interrupted(void)
{
    // Ack before the chip is read: a vector is never masked (drivers §3.5).
    (void)vx_line_ack(rge.drv->line, 1);
    rge.interrupts++;
    if (rge.quiet)
        return;
    struct vx_stream_fault fault[4];
    uint64_t faults = 0;
    if (vx_stream_faults(rge.drv->stream, fault, 4, &faults) == VX_OK && faults) {
        drv_say_faults("rge", fault, faults);
        after_reset(drvq_reset(&rge.q, PORT_ERROR_IO));
        return;
    }
    serve_chip();
}

static bool watched(void)
{
    for (unsigned i = 0; i < PORT_CLIENTS; i++)
        if (rge.watch[i])
            return true;
    return false;
}

static uint64_t deadline(void)
{
    if (rge.quiet)
        return 0;
    // Autonegotiation's end is looked for too, should its interrupt be lost.
    if (!rge.poll_at && !rge.speed && watched())
        rge.poll_at = drv_now() + LINK_POLL_NS;
    uint64_t at = drvq_deadline(&rge.q);
    return rge.poll_at && (!at || rge.poll_at < at) ? rge.poll_at : at;
}

static void expired(void)
{
    if (rge.quiet)
        return;
    uint64_t at = drv_now();
    if (rge.poll_at && rge.poll_at <= at) {
        rge.poll_at = 0;
        serve_chip();
    }
    uint64_t due = drvq_deadline(&rge.q);
    if (!due || due > at)
        return;
    sent_frames(); // done, and its interrupt not yet seen
    check_link();
    // A frame the chip holds with the link down has no wire to go out on: no
    // failure of the chip's.
    if (!rge.speed) {
        for (unsigned n = 0; n < rge.q.depth; n++)
            if (rge.q.slot[n].io)
                rge.q.slot[n].deadline = at + NET_SEND_NS;
        return;
    }
    bool reset;
    bool going = drvq_expire(&rge.q, &reset);
    if (reset)
        after_reset(going);
}

// ---- the device ----

static const char *code_name(enum rge_code c)
{
    return c == RGE_CODE_LOADED ? "loaded" : c == RGE_CODE_HELD ? "held" : "none";
}

static const char *probe(struct drv *d)
{
    rge.drv = d;
    if (!rge_map(&rge.chip.hw, d))
        return "no registers in BAR 2";
    if (!rge_supported(&rge.chip))
        return "not an RTL8126_2";
    // A warm boot's link is judged before the first reset. Then quiet before
    // anything: firmware or an instance before may have left the chip running.
    rge_judge(&rge.chip);
    if (!rge_stop(&rge.chip))
        return "its reset does not end";
    rge_mac_address(&rge.chip, rge.mac);
    static const uint8_t none[6];
    if (rge.mac[0] & 1 || !memcmp(rge.mac, none, 6))
        return "it has no MAC address";
    if (drv_page(d, VX_MAP_READ | VX_MAP_WRITE, &rge.rx_ring) != VX_OK ||
        drv_page(d, VX_MAP_READ | VX_MAP_WRITE, &rge.tx_ring) != VX_OK)
        return "no memory for its rings";
    for (unsigned i = 0; i < RX_RING / 2; i++) {
        if (drv_page(d, VX_MAP_READ | VX_MAP_WRITE, &rge.receive[i]) != VX_OK)
            return "no memory to receive in";
    }
    drvq_init(&rge.q, &queue_ops, SENDS, NET_SEND_NS, 0);
    const char *why = bring_up();
    if (!why)
        vx_print("rge: mac %02x:%02x:%02x:%02x:%02x:%02x, code MAC %s PHY %s, link %s%s%s",
                 rge.mac[0], rge.mac[1], rge.mac[2], rge.mac[3], rge.mac[4], rge.mac[5],
                 code_name(rge.chip.mac_code), code_name(rge.chip.phy_code),
                 rge.speed ? "up" : "down", rge.chip.link_kept ? ", kept" : "",
                 d->confined ? ", confined" : "");
    return why;
}

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out,
                    "mac=%02x:%02x:%02x:%02x:%02x:%02x link=%u speed=%u received=%llu sent=%llu "
                    "dropped=%llu errors=%llu interrupts=%llu confined=%u code-mac=%s code-phy=%s "
                    "link-kept=%u\n",
                    rge.mac[0], rge.mac[1], rge.mac[2], rge.mac[3], rge.mac[4], rge.mac[5],
                    rge.speed ? 1u : 0u, rge.speed, (unsigned long long)rge.received,
                    (unsigned long long)rge.sent, (unsigned long long)rge.dropped,
                    (unsigned long long)rge.errors, (unsigned long long)rge.interrupts,
                    rge.drv->confined ? 1u : 0u, code_name(rge.chip.mac_code),
                    code_name(rge.chip.phy_code), rge.chip.link_kept ? 1u : 0u);
}

static bool quiesce(void)
{
    // The PHY is not touched: the link stays up for the next instance, or the
    // next kernel, to keep. The instance may go on running a while: nothing of
    // it touches the chip's mask or rings after this.
    rge.quiet = true;
    return rge_stop(&rge.chip);
}

static void stray(void)
{
    rge.stray = true;
}

int vx_main(void)
{
    static const struct driver driver = {.name = "rge",
                                         .probe = probe,
                                         .status = status,
                                         .interrupted = interrupted,
                                         .quiesce = quiesce,
                                         .deadline = deadline,
                                         .expired = expired,
                                         .stray = stray,
                                         .port = &rge.port,
                                         .host = &host};
    drv_run(&driver);
}
