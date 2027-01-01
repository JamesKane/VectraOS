// SPDX-License-Identifier: BSD-2-Clause
// The cards, each by a port session to its driver (drivers §3.9, drvclass/net.h).
// For each, one buffer of slots: RECEIVES always posted, the others for frames
// to send, with a short queue behind them. A frame that finds both full is
// dropped, as a network may. Card netN is interface N; those past
// INET_INTERFACES are left alone.
#include <drvclass/net.h>
#include <port/kit.h>
#include "net.h"

#define SLOT 2048u
// PORT_DEPTH in all. Most are receives: the driver drops a frame that no
// receive waits for.
#define RECEIVES 12u
#define SENDS (PORT_DEPTH - RECEIVES)
#define BACKLOG 32u
#define PAGES (PORT_DEPTH * SLOT / VX_PAGE_SIZE)

struct nic {
    struct port port;
    struct handle service;
    bool known, open; // known: it has been open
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

uint64_t nic_dropped(unsigned index)
{
    return nics[index].dropped;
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
    net_unlink(index_of(nic));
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

void nic_send(unsigned index, const uint8_t *frame, size_t length)
{
    struct nic *nic = &nics[index];
    if (!nic->open || length > INET_FRAME_MAX)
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
            if (done.tag < PORT_DEPTH)
                nic->busy[done.tag - RECEIVES] = false;
            while (nic->queued && post(nic, nic->backlog[nic->first].bytes,
                                       nic->backlog[nic->first].length)) {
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
            net_input(index_of(nic), frame, n);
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
    if (!net_add_interface(index) || port_info(&nic->port, &mac, &mtu, &link) ||
        mtu < INET_FRAME_MAX || port_buffer(&nic->port, PAGES, &nic->buffer, &nic->at) ||
        (nic->source = dispatch_signal(&net.loop, nic->port.done, PORT_DONE | PORT_GONE, completed,
                                       nic)) < 0) {
        port_close(&nic->port);
        vx_close(&nic->service);
        nic->open = false;
        return;
    }
    nic->known = true;
    memset(nic->busy, 0, sizeof nic->busy);
    nic->first = nic->queued = 0;
    for (unsigned i = 0; i < RECEIVES; i++)
        receive(nic, i);
    uint8_t address[INET_MAC];
    for (unsigned i = 0; i < INET_MAC; i++)
        address[i] = (uint8_t)(mac >> (8 * i));
    vx_print("net: net%u open, link %s", index, link ? "up" : "down");
    net_link(index, address, link != 0);
}

void nic_open(struct ns *ns)
{
    unsigned found = 0;
    if (ns_list(ns, "/dev/net", see, &found))
        return;
    // In the order of their numbers, so that 0 is first.
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        if (found >> i & 1 && !nics[i].open)
            open_card(ns, i);
    }
}
