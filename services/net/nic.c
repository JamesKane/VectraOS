// SPDX-License-Identifier: BSD-2-Clause
// The cards, each by a port session to its driver (drivers §3.9, drvclass/net.h).
// For each, one buffer of slots: RECEIVES always posted, the others for frames
// to send, with a short queue behind them. A frame that finds both full is
// dropped, as a network may. Cards past INET_INTERFACES are left alone.
//
// A card is given an interface, the lowest free, when its link first comes up,
// and keeps it. So ipifc/0, which has the node file's settings and is the one
// others read, is the first card with a wire in it, whatever its number. A
// driver that reports no link changes has its card given one as it is found.
//
// The link is asked after with a request the driver completes when it changes
// (NET_OP_LINK): what comes up later is configured then.
#include <drvclass/net.h>
#include <port/kit.h>
#include "net.h"

#define SLOT 2048u
// PORT_DEPTH in all. Most are receives: the driver drops a frame that no
// receive waits for.
#define RECEIVES 12u
#define SENDS (PORT_DEPTH - RECEIVES)
// The link request's tag. It takes one of the PORT_DEPTH while it is out, and a
// frame that then finds no place waits in the backlog.
#define LINK_TAG PORT_DEPTH
#define BACKLOG 32u
#define PAGES (PORT_DEPTH * SLOT / VX_PAGE_SIZE)

struct nic {
    struct port port;
    struct handle service;
    bool known, open; // known: it has been open
    char dma[32];     // devmgr's word on what confines it
    bool placed;      // it has an interface
    unsigned iface;   // which
    uint8_t mac[INET_MAC];
    int source;
    uint8_t *at;
    unsigned buffer;
    bool busy[SENDS];
    struct {
        uint16_t length;
        uint8_t bytes[INET_FRAME_MAX];
    } backlog[BACKLOG];
    unsigned first, queued;
    uint64_t dropped;
};

static struct nic nics[INET_INTERFACES];

static unsigned index_of(const struct nic *nic)
{
    return (unsigned)(nic - nics);
}

// The card with interface `iface`, or null.
static struct nic *nic_of(unsigned iface)
{
    for (unsigned i = 0; i < INET_INTERFACES; i++)
        if (nics[i].placed && nics[i].iface == iface)
            return &nics[i];
    return nullptr;
}

bool nic_waiting(void)
{
    bool any = false;
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        if (nics[i].known && !nics[i].open)
            return true;
        any |= nics[i].open;
    }
    return !any;
}

uint64_t nic_dropped(unsigned iface)
{
    const struct nic *nic = nic_of(iface);
    return nic ? nic->dropped : 0;
}

static void shut(struct nic *nic)
{
    if (nic->source >= 0)
        dispatch_remove(&net.loop, nic->source);
    nic->source = -1;
    port_close(&nic->port);
    vx_close(&nic->service);
    nic->open = false;
    nic->queued = 0;
    if (nic->placed)
        net_unlink(nic->iface);
}

// The card's link, said to its interface, which it is given if it has none.
static void tell(struct nic *nic, bool up)
{
    if (!nic->placed) {
        unsigned iface = 0;
        while (iface < INET_INTERFACES && nic_of(iface))
            iface++;
        if (iface == INET_INTERFACES || !net_add_interface(iface))
            return;
        nic->placed = true;
        nic->iface = iface;
        if (iface != index_of(nic))
            vx_print("net: net%u is ipifc/%u", index_of(nic), iface);
    }
    net_link(nic->iface, nic->mac, up);
    if (net.iface[nic->iface])
        memcpy(net.iface[nic->iface]->dma, nic->dma, sizeof nic->dma);
}

// devmgr's line for net<index>, without the name.
static void confinement(struct ns *ns, unsigned index, char *out, size_t size)
{
    char text[512], name[8];
    size_t got = 0;
    out[0] = '\0';
    if (ns_read_file(ns, "/dev/net/dma", text, sizeof text - 1, &got))
        return;
    text[got] = '\0';
    size_t n = vx_snprintf(name, sizeof name, "net%u ", index);
    for (const char *line = text; *line;) {
        size_t length = 0;
        while (line[length] && line[length] != '\n')
            length++;
        if (length > n && length - n < size && !memcmp(line, name, n)) {
            memcpy(out, line + n, length - n);
            out[length - n] = '\0';
            return;
        }
        line += length + (line[length] == '\n');
    }
}

static void watch_link(struct nic *nic, bool up)
{
    (void)port_submit(&nic->port, NET_OP_LINK, up, 0, 0, 0, LINK_TAG);
}

static void receive(struct nic *nic, unsigned i)
{
    (void)port_submit(&nic->port, NET_OP_RECEIVE, 0, nic->buffer, i * SLOT, SLOT, i);
}

// False: every send slot is with the driver.
static bool post(struct nic *nic, const uint8_t *frame, size_t length)
{
    unsigned i = 0;
    while (i < SENDS && nic->busy[i])
        i++;
    if (i == SENDS)
        return false;
    uint32_t offset = (RECEIVES + i) * SLOT;
    uint8_t *to = nic->at + offset;
    memcpy(to, frame, length);
    if (length < NET_FRAME_MIN) {
        memset(to + length, 0, NET_FRAME_MIN - length);
        length = NET_FRAME_MIN;
    }
    if (!port_submit(&nic->port, NET_OP_TRANSMIT, 0, nic->buffer, offset, (uint32_t)length,
                     RECEIVES + i))
        return false;
    nic->busy[i] = true;
    return true;
}

void nic_send(unsigned iface, const uint8_t *frame, size_t length)
{
    struct nic *nic = nic_of(iface);
    if (!nic || !nic->open || length > INET_FRAME_MAX)
        return;
    if (!nic->queued && post(nic, frame, length))
        return;
    if (nic->queued == BACKLOG) {
        nic->dropped++;
        return;
    }
    unsigned at = (nic->first + nic->queued++) % BACKLOG;
    nic->backlog[at].length = (uint16_t)length;
    memcpy(nic->backlog[at].bytes, frame, length);
}

static void completed(void *ctx, uint64_t bits)
{
    struct nic *nic = ctx;
    if (bits & PORT_GONE)
        nic->port.gone = true;
    struct queue_cqe done;
    // Bounded: a driver that answers as fast as it is asked does not hold us.
    unsigned turn = 0;
    for (; turn < 4 * PORT_DEPTH && port_reap(&nic->port, &done); turn++) {
        if (done.status == PORT_ERROR_GONE) {
            vx_print("net: net%u's driver is gone", index_of(nic));
            shut(nic);
            return;
        }
        if (done.tag >= RECEIVES) {
            if (done.tag < PORT_DEPTH) {
                nic->busy[done.tag - RECEIVES] = false;
            } else if (!done.status) {
                // Asked again first: what is sent on hearing of it may take
                // the place this one leaves.
                watch_link(nic, done.count != 0);
                tell(nic, done.count != 0);
            } else if (!nic->placed) {
                tell(nic, false); // its driver reports no changes
            }
            while (nic->queued &&
                   post(nic, nic->backlog[nic->first].bytes, nic->backlog[nic->first].length)) {
                nic->first = (nic->first + 1) % BACKLOG;
                nic->queued--;
            }
            continue;
        }
        unsigned i = (unsigned)done.tag;
        if (!done.status && done.count <= INET_FRAME_MAX) {
            // A copy of our own: the slot goes straight back.
            static uint8_t frame[INET_FRAME_MAX];
            uint32_t n = done.count;
            memcpy(frame, nic->at + i * SLOT, n);
            receive(nic, i);
            if (nic->placed)
                net_input(nic->iface, frame, n);
        } else {
            receive(nic, i);
        }
    }
    // There may be more, and nothing else that would say so.
    if (turn == 4 * PORT_DEPTH)
        (void)vx_signal_raise(nic->port.done, PORT_DONE);
}

// The names under /dev/net that are cards of ours: a bit for each index.
static void see(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    unsigned *found = ctx;
    if (!memcmp(name, "net", 3) && name[3] >= '0' && name[3] < '0' + INET_INTERFACES && !name[4])
        *found |= 1u << (name[3] - '0');
}

static void open_card(struct ns *ns, unsigned index)
{
    struct nic *nic = &nics[index];
    nic->source = -1;
    char path[32];
    size_t n = vx_snprintf(path, sizeof path, "/dev/net/net%u", index);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    if (ns_connect(ns, path, &nic->service))
        return;
    if (port_open(&nic->port, vx_self(), nic->service)) {
        vx_close(&nic->service);
        return;
    }
    nic->open = true;
    uint64_t mac = 0, mtu = 0, link = 0;
    if (port_info(&nic->port, &mac, &mtu, &link) || mtu < INET_FRAME_MAX ||
        port_buffer(&nic->port, PAGES, &nic->buffer, &nic->at) ||
        (nic->source = dispatch_signal(&net.loop, nic->port.done, PORT_DONE | PORT_GONE, completed,
                                       nic)) < 0) {
        port_close(&nic->port);
        vx_close(&nic->service);
        nic->open = false;
        return;
    }
    nic->known = true;
    confinement(ns, index, nic->dma, sizeof nic->dma);
    memset(nic->busy, 0, sizeof nic->busy);
    nic->first = nic->queued = 0;
    for (unsigned i = 0; i < RECEIVES; i++)
        receive(nic, i);
    for (unsigned i = 0; i < INET_MAC; i++)
        nic->mac[i] = (uint8_t)(mac >> (8 * i));
    vx_print("net: net%u open, link %s", index, link ? "up" : "down");
    watch_link(nic, link != 0);
    if (link || nic->placed)
        tell(nic, link != 0);
}

void nic_open(struct ns *ns)
{
    unsigned found = 0;
    if (ns_list(ns, "/dev/net", see, &found))
        return;
#if VX_DEBUG
    // Its mount of devmgr's tree is the cards and no more (M07-1 §3.4).
    static bool looked;
    if (!looked) {
        looked = true;
        unsigned none = 0;
        vx_print("vx-check: m7.net.confined %s",
                 ns_list(ns, "/dev/block", see, &none) ? "pass" : "fail");
    }
#endif
    // In the order of their numbers, so that 0 is first.
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        if (found >> i & 1 && !nics[i].open)
            open_card(ns, i);
    }
}
