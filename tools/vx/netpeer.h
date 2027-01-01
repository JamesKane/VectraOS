// SPDX-License-Identifier: BSD-2-Clause
// The host's end of the network boot scenario: an echo of TCP on ::1 and of UDP
// on 127.0.0.1 and ::1, which the guest reaches through QEMU's user network
// (10.0.2.2 and fec0::2).
#pragma once
#include <stdint.h>

struct netpeer {
    uint16_t tcp6, udp;
    int pid; // of the child that serves; 0: none
};

struct netpeer netpeer_start(void);
void netpeer_stop(struct netpeer *p);
