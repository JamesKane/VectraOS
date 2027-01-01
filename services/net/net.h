// SPDX-License-Identifier: BSD-2-Clause
// Between the files of net (services §3.1). One thread, the dispatcher's, owns
// the stack, the conversations and the card.
#pragma once
#include <inet/dhcp.h>
#include <inet/scope.h>
#include <inet/tcp.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define SECOND UINT64_C(1000000000)

struct net {
    struct dispatcher loop;
    struct dispatch_timer timer; // the stack's next deadline
    struct nodetree *tree;
    struct nodeserve serve;

    struct inet inet;
    struct tcp tcp;
    struct dhcp dhcp;
    bool started;    // the stack has a MAC address
    bool link;       // the card's port is open and its link up
    bool relinquish; // the address went: connections are to be dropped
};

extern struct net net;

uint64_t net_now(void);
uint32_t net_random(void);

// ---- nic.c ----

// Opens the card's port if it is not open. Waits for other services, so it is
// not for a dispatcher's handler.
void nic_open(struct ns *ns);
bool nic_is_open(void);
void nic_send(const uint8_t *frame, size_t length);
uint64_t nic_dropped(void);

// ---- the stack (main.c) ----

// A frame from the card.
void net_input(const uint8_t *frame, size_t length);
// The card is open, with this address.
void net_link(const uint8_t mac[INET_MAC], bool up);

// ---- conv.c ----

bool conv_setup(struct treenode *root);
struct tcp_conn *conv_accept(struct tcp_conn *listener);
void conv_event(struct tcp_conn *c);
void conv_drop_all(const char *why); // the address is gone
void conv_tick(uint64_t now);
uint64_t conv_deadline(void);
