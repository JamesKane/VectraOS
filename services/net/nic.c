// SPDX-License-Identifier: BSD-2-Clause
// The card, by a port session to its driver (drivers §3.9, drvclass/net.h). One
// buffer of slots: RECEIVES always posted, the others for frames to send, with
// a short queue behind them. A frame that finds both full is dropped, as a
// network may.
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

static struct {
    struct port port;
    struct handle service;
    bool open;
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
} nic = {.source = -1};

bool nic_is_open(void)
{
    return nic.open;
}

uint64_t nic_dropped(void)
{
    return nic.dropped;
}

static void shut(void)
{
    if (nic.source >= 0)
        dispatch_remove(&net.loop, nic.source);
    nic.source = -1;
    port_close(&nic.port);
    vx_close(&nic.service);
    nic.open = false;
    nic.queued = 0;
    net.link = false;
}

static void receive(unsigned i)
{
    (void)port_submit(&nic.port, NET_OP_RECEIVE, 0, nic.buffer, i * SLOT, SLOT, i);
}

// False: every send slot is with the driver.
static bool post(const uint8_t *frame, size_t length)
{
    unsigned i = 0;
    while (i < SENDS && nic.busy[i])
        i++;
    if (i == SENDS)
        return false;
    uint32_t offset = (RECEIVES + i) * SLOT;
    uint8_t *to = nic.at + offset;
    memcpy(to, frame, length);
    if (length < NET_FRAME_MIN) {
        memset(to + length, 0, NET_FRAME_MIN - length);
        length = NET_FRAME_MIN;
    }
    if (!port_submit(&nic.port, NET_OP_TRANSMIT, 0, nic.buffer, offset, (uint32_t)length,
                     RECEIVES + i))
        return false;
    nic.busy[i] = true;
    return true;
}

void nic_send(const uint8_t *frame, size_t length)
{
    if (!nic.open || length > INET_FRAME_MAX)
        return;
    if (!nic.queued && post(frame, length))
        return;
    if (nic.queued == BACKLOG) {
        nic.dropped++;
        return;
    }
    unsigned at = (nic.first + nic.queued++) % BACKLOG;
    nic.backlog[at].length = (uint16_t)length;
    memcpy(nic.backlog[at].bytes, frame, length);
}

static void completed(void *ctx, uint64_t bits)
{
    (void)ctx;
    if (bits & PORT_GONE)
        nic.port.gone = true;
    struct queue_cqe done;
    // Bounded: a driver that answers as fast as it is asked does not hold us.
    unsigned turn = 0;
    for (; turn < 4 * PORT_DEPTH && port_reap(&nic.port, &done); turn++) {
        if (done.status == PORT_ERROR_GONE) {
            vx_print("net: the card's driver is gone");
            shut();
            return;
        }
        if (done.tag >= RECEIVES) {
            if (done.tag < PORT_DEPTH)
                nic.busy[done.tag - RECEIVES] = false;
            while (nic.queued &&
                   post(nic.backlog[nic.first].bytes, nic.backlog[nic.first].length)) {
                nic.first = (nic.first + 1) % BACKLOG;
                nic.queued--;
            }
            continue;
        }
        unsigned i = (unsigned)done.tag;
        if (!done.status && done.count <= INET_FRAME_MAX) {
            // A copy of our own: the slot goes straight back.
            static uint8_t frame[INET_FRAME_MAX];
            uint32_t n = done.count;
            memcpy(frame, nic.at + i * SLOT, n);
            receive(i);
            net_input(frame, n);
        } else {
            receive(i);
        }
    }
    // There may be more, and nothing else that would say so.
    if (turn == 4 * PORT_DEPTH)
        (void)vx_signal_raise(nic.port.done, PORT_DONE);
}

struct first {
    char name[32];
};

static void see(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    struct first *f = ctx;
    size_t n = strlen(name);
    if (!f->name[0] && n < sizeof f->name)
        memcpy(f->name, name, n + 1);
}

void nic_open(struct ns *ns)
{
    // One interface so far: the first card there is.
    struct first f = {};
    if (ns_list(ns, "/dev/net", see, &f) || !f.name[0])
        return;
    char path[64];
    size_t n = vx_snprintf(path, sizeof path, "/dev/net/%s", f.name);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    if (ns_connect(ns, path, &nic.service))
        return;
    if (port_open(&nic.port, vx_self(), nic.service)) {
        vx_close(&nic.service);
        return;
    }
    nic.open = true;
    uint64_t mac = 0, mtu = 0, link = 0;
    if (port_info(&nic.port, &mac, &mtu, &link) || mtu < INET_FRAME_MAX ||
        port_buffer(&nic.port, PAGES, &nic.buffer, &nic.at) ||
        (nic.source = dispatch_signal(&net.loop, nic.port.done, PORT_DONE | PORT_GONE, completed,
                                      nullptr)) < 0) {
        shut();
        return;
    }
    memset(nic.busy, 0, sizeof nic.busy);
    nic.first = nic.queued = 0;
    for (unsigned i = 0; i < RECEIVES; i++)
        receive(i);
    uint8_t address[INET_MAC];
    for (unsigned i = 0; i < INET_MAC; i++)
        address[i] = (uint8_t)(mac >> (8 * i));
    vx_print("net: %s open, link %s", f.name, link ? "up" : "down");
    net_link(address, link != 0);
}
