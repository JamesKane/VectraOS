// SPDX-License-Identifier: BSD-2-Clause
// One interface's Ethernet, ARP (RFC 826), IPv4 (RFC 791) and ICMP (RFC 792),
// with neighbour states after RFC 4861. It makes no calls: the caller gives it
// each frame and the time, and takes what it sends and delivers through the two
// sets of functions. A function given here must not call back in. Addresses are
// in host order; times are nanoseconds of one monotonic clock.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define INET_MAC 6
#define INET_FRAME_MAX 1514                         // without the checksum the device adds
#define INET_PAYLOAD_MAX (INET_FRAME_MAX - 14 - 20) // of one IPv4 datagram
#define INET_NEIGHBOURS 32
#define INET_NEVER UINT64_MAX
#define INET_BROADCAST UINT32_C(0xFFFFFFFF)

#define INET_PROTO_ICMP 1
#define INET_PROTO_TCP 6
#define INET_PROTO_UDP 17

#define INET_RETRY_NS UINT64_C(1000000000)      // between ARP requests
#define INET_TRIES 3                            // then the neighbour is given up
#define INET_REACHABLE_NS UINT64_C(30000000000) // then stale: probed when used

enum inet_error {
    INET_OK,
    INET_NO_ADDRESS,  // the interface has none, and this is not a broadcast
    INET_UNREACHABLE, // off the link with no gateway
    INET_TOO_BIG,     // nothing is fragmented
};

// Why a datagram we sent did not arrive.
enum inet_unreachable {
    INET_UNREACHABLE_HOST, // no neighbour answered, or ICMP said so
    INET_UNREACHABLE_PORT,
    INET_UNREACHABLE_SIZE, // it needed fragmenting; `mtu` is what fits
    INET_UNREACHABLE_NET,
};

struct inet_ops {
    void (*send)(void *ctx, const uint8_t *frame, size_t length);
    // A datagram for us, but for ICMP's own.
    void (*deliver)(void *ctx, uint8_t protocol, uint32_t source, uint32_t destination,
                    const uint8_t *payload, size_t length);
    // `head` is the start of the payload we sent (at least 8 bytes of it when
    // there were that many), for finding the conversation.
    void (*failed)(void *ctx, uint8_t protocol, uint32_t destination, enum inet_unreachable why,
                   uint16_t mtu, const uint8_t *head, size_t length);
    void *ctx;
};

enum inet_neighbour_state : uint8_t {
    INET_FREE,
    INET_INCOMPLETE, // asked, not answered; holds one datagram
    INET_REACHABLE,
    INET_STALE, // used as it is, and probed when next used
    INET_PROBE,
};

struct inet_neighbour {
    enum inet_neighbour_state state;
    uint8_t mac[INET_MAC];
    uint8_t tries;
    bool sent; // something of ours has gone to it, not only been heard from it
    uint32_t address;
    uint64_t deadline, used;
    size_t held; // the frame waiting for the answer, or 0
    uint8_t frame[INET_FRAME_MAX];
};

struct inet_counters {
    uint64_t malformed, not_ours, fragments, checksum, conflicts;
};

struct inet {
    struct inet_ops ops;
    uint8_t mac[INET_MAC];
    uint32_t address, mask, gateway; // address 0: none
    uint16_t id;
    uint32_t probing; // an address being looked for before it is taken, or 0
    bool probe_answered;
    struct inet_neighbour neighbour[INET_NEIGHBOURS];
    struct inet_counters count;
};

void inet_init(struct inet *s, const uint8_t mac[INET_MAC], const struct inet_ops *ops);
// Forgets every neighbour. prefix is 0 to 32; gateway 0 is none.
void inet_configure(struct inet *s, uint32_t address, unsigned prefix, uint32_t gateway);
void inet_input(struct inet *s, const uint8_t *frame, size_t length, uint64_t now);
// Sends one datagram, with DF set. Held, not lost, while its neighbour is asked.
enum inet_error inet_send(struct inet *s, uint8_t protocol, uint32_t destination,
                          const uint8_t *payload, size_t length, uint64_t now);
// Asks whether anyone has `address` (RFC 5227), with no sender address.
// s->probe_answered says if anyone did, or asks for it too. address 0 ends it.
void inet_probe(struct inet *s, uint32_t address);
void inet_tick(struct inet *s, uint64_t now);
uint64_t inet_deadline(const struct inet *s); // INET_NEVER: nothing to do

// The Internet checksum (RFC 1071) of data, added to `sum` from an earlier part
// of even length. Fold with inet_checksum_end.
uint32_t inet_checksum(const void *data, size_t length, uint32_t sum);
uint16_t inet_checksum_end(uint32_t sum);
