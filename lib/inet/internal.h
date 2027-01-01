// SPDX-License-Identifier: BSD-2-Clause
// What the files of the stack share: Ethernet, the neighbour table and loopback.
#pragma once
#include <inet/inet.h>
#include <rt/string.h>

#include "bytes.h"

#define ETHER 14
#define ETHER_IPV4 0x0800
#define ETHER_ARP 0x0806
#define ETHER_IPV6 0x86dd
#define IPV4 20
#define IPV6 40
#define TTL 64

// Fills in the Ethernet header of frame and hands it to the card.
void inet_transmit(struct inet *s, uint8_t *frame, size_t length, const uint8_t to[INET_MAC],
                   uint16_t type);
struct inet_neighbour *inet_neighbour_find(struct inet *s, const struct inet_addr *address);
// An entry for one only heard from (heard), or for one we send to; may be null
// for the former.
struct inet_neighbour *inet_neighbour_room(struct inet *s, bool heard);
// The neighbour said what its address is: send what waited.
void inet_neighbour_confirm(struct inet *s, struct inet_neighbour *n, const uint8_t mac[INET_MAC],
                            uint64_t now);
// Sends `packet` (an IP datagram) to the next hop, asking for its address first
// if need be.
void inet_output(struct inet *s, const struct inet_addr *next, const uint8_t *packet, size_t length,
                 uint64_t now);
// Queues a datagram to ourselves.
void inet_loop(struct inet *s, const uint8_t *packet, size_t length);
// Whether the address is this interface's, or a loopback one.
bool inet_owns(const struct inet *s, const struct inet_addr *address);

// ---- ip6.c ----

void inet6_input(struct inet *s, const uint8_t *frame_mac, const uint8_t *ip, size_t length,
                 uint64_t now, bool looped);
enum inet_error inet6_send(struct inet *s, uint8_t protocol, const struct inet_addr *source,
                           const struct inet_addr *destination, const uint8_t *payload,
                           size_t length, uint64_t now);
// A neighbour solicitation for `target`, to `mac`, or to its multicast if null.
void inet6_solicit(struct inet *s, const struct inet_addr *target, const uint8_t *mac);
void inet6_tick(struct inet *s, uint64_t now);
uint64_t inet6_deadline(const struct inet *s);
// How well this interface leads to `destination`: 0 not at all.
unsigned inet6_reach(const struct inet *s, const struct inet_addr *destination);
enum inet_error inet6_source(const struct inet *s, const struct inet_addr *destination,
                             struct inet_addr *source);
// Whether frames to this multicast MAC are for us.
bool inet6_wants(const struct inet *s, const uint8_t mac[INET_MAC]);
