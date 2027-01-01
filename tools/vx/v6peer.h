// SPDX-License-Identifier: BSD-2-Clause
// A host of our own on the guest's wire, to reach the guest over IPv6: QEMU's
// user network forwards no IPv6 port to it. A process runs lib/inet over
// datagrams of Ethernet frames, and relays a port of 127.0.0.1 to a port of the
// guest's link-local address.
#pragma once
#include <stdint.h>

struct v6peer {
    uint16_t port;       // 127.0.0.1's, which is relayed
    uint16_t qemu, ours; // the UDP ports the frames go between
    int pid;             // 0: none
};

// The card's address is QEMU's default, 52:54:00:12:34:56.
struct v6peer v6peer_start(uint16_t guest_port);
void v6peer_stop(struct v6peer *p);
