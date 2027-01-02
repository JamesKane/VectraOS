// SPDX-License-Identifier: BSD-2-Clause
// Between the files of net (services §3.1). One thread, the dispatcher's, owns
// the stack, the conversations and the cards.
#pragma once
#include <inet/dhcp.h>
#include <inet/netconf.h>
#include <inet/scope.h>
#include <inet/tcp.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define SECOND UINT64_C(1000000000)

// ipifc/N: a card's interface. Which card's is nic.c's to say. 0 is there from
// the start; the others from when a card is given them. None goes.
struct iface {
    unsigned index;
    struct inet inet;
    struct dhcp dhcp;
    struct netconf config; // what ctl has changed, and of 0 the node file's
    uint8_t seed[32];      // for DHCP's ids
    bool started;          // it has a MAC address
    bool link;             // the card's port is open and its link up
    char dma[32];          // what confines the card's DMA, as devmgr says it
};

struct net {
    struct dispatcher loop;
    struct dispatch_timer timer; // the stack's next deadline
    struct nodetree *tree;
    struct nodeserve serve;

    struct inet_set set;
    struct iface *iface[INET_INTERFACES]; // null: no card has had that number
    struct tcp tcp;                       // one over all the interfaces
    bool started;                         // some interface has a MAC address
    bool relinquish;                      // an address went: its connections are to be dropped
};

extern struct net net;

uint64_t net_now(void);
uint32_t net_random(void);

// ---- nic.c ----

// Opens the port of each card that is not open. Waits for other services, so it
// is not for a dispatcher's handler.
void nic_open(struct ns *ns);
// No card is open, or one that was is not: it is looked for often.
bool nic_waiting(void);
// To the card of interface `index`; and what was dropped for want of room.
void nic_send(unsigned index, const uint8_t *frame, size_t length);
uint64_t nic_dropped(unsigned index);

// ---- the stack (main.c) ----

// Makes ipifc/index if it is not there. False: no memory.
bool net_add_interface(unsigned index);
// What the conversations ask through: interface 0's, which sees them all.
struct inet *net_stack(void);
// A frame for interface `index`.
void net_input(unsigned index, const uint8_t *frame, size_t length);
// Interface `index`'s card is open, with this address and link. Said again
// when the link changes.
void net_link(unsigned index, const uint8_t mac[INET_MAC], bool up);
// Its card's port has been closed.
void net_unlink(unsigned index);

// ---- conv.c ----

bool conv_setup(struct treenode *root);
struct tcp_conn *conv_accept(struct tcp_conn *listener);
void conv_event(struct tcp_conn *c);
// An address is gone: every connection that was on one that is ours no more.
void conv_drop(const char *why);
void conv_udp_input(const struct inet_addr *source, const struct inet_addr *destination,
                    const struct inet_udp *udp);
void conv_udp_failed(const struct inet_addr *destination, enum inet_unreachable why,
                     const uint8_t *head, size_t length);
// Whether the caller whose request is running has the scope word.
bool conv_permitted(enum inet_scope what);
void conv_tick(uint64_t now);
uint64_t conv_deadline(void);
