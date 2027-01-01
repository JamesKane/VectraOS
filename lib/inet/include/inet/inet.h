// SPDX-License-Identifier: BSD-2-Clause
// One interface's (struct inet; several are joined in a struct inet_set)
// Ethernet, ARP (RFC 826), IPv4 (RFC 791), ICMP (RFC 792),
// IPv6 (RFC 8200), ICMPv6 (RFC 4443), neighbour discovery (RFC 4861) and address
// autoconfiguration (RFC 4862), with loopback. It makes no calls: the caller
// gives it each frame and the time, and takes what it sends and delivers through
// the two sets of functions. A function given here must not call back in.
// Addresses of either family are struct inet_addr (inet/addr.h); the IPv4
// configuration is in host order. Times are nanoseconds of one monotonic clock.
#pragma once
#include <inet/addr.h>

#define INET_MAC 6
#define INET_FRAME_MAX 1514                         // without the checksum the device adds
#define INET_PAYLOAD_MAX (INET_FRAME_MAX - 14 - 20) // of one IPv4 datagram
#define INET_NEIGHBOURS 64                          // of both families, each interface's
#define INET_INTERFACES 4
#define INET_LOOPBACK 64 // datagrams to ourselves waiting to be delivered
// IPv4 fragments are put together into a datagram no bigger than one frame
// carries, INET_PAYLOAD_MAX, this many at once, each for so long from its first.
#define INET_REASSEMBLIES 4
#define INET_REASSEMBLY_NS UINT64_C(15000000000)
#define INET6_MTU_MIN 1280
#define INET6_ADDRESSES 6
#define INET6_ROUTERS 3
#define INET6_PREFIXES 4
#define INET6_DNS 3
#define INET_NEVER UINT64_MAX
#define INET_BROADCAST UINT32_C(0xFFFFFFFF)

#define INET_PROTO_ICMP 1
#define INET_PROTO_TCP 6
#define INET_PROTO_UDP 17
#define INET_PROTO_ICMPV6 58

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
    // A datagram for us, but for what ICMP and ICMPv6 deal with themselves.
    void (*deliver)(void *ctx, uint8_t protocol, const struct inet_addr *source,
                    const struct inet_addr *destination, const uint8_t *payload, size_t length);
    // `head` is the start of the payload we sent (at least 8 bytes of it when
    // there were that many), for finding the conversation.
    void (*failed)(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                   enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length);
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
    bool sent;                // something of ours has gone to it, not only been heard from it
    struct inet_addr address; // IPv4 ones are asked by ARP, the others by NS
    uint64_t deadline, used;
    size_t held; // the frame waiting for the answer, or 0
    uint8_t frame[INET_FRAME_MAX];
};

struct inet_counters {
    uint64_t malformed, not_ours, checksum, conflicts;
    uint64_t fragments; // dropped: IPv4 ones that did not fit or overlapped, IPv6 ones
};

enum inet6_state : uint8_t {
    INET6_NONE,
    INET6_TENTATIVE, // being checked (RFC 4862 §5.4); not used yet
    INET6_PREFERRED,
    INET6_DEPRECATED, // not chosen for new connections
    INET6_DUPLICATE,  // another has it
};

struct inet6_address {
    enum inet6_state state;
    bool autoconf; // from a router's prefix, and lives as long as it says
    uint8_t prefix;
    struct inet_addr address;
    uint64_t probe_at, preferred_until, valid_until;
};

struct inet6_router {
    struct inet_addr address;
    uint64_t until; // 0: free
};

struct inet6_prefix {
    struct inet_addr prefix;
    uint8_t length;
    uint64_t until; // 0: free
};

struct inet6_server {
    struct inet_addr address;
    uint64_t until; // 0: free
};

struct inet6 {
    bool up;
    struct inet6_address address[INET6_ADDRESSES]; // [0] is the link-local one
    struct inet6_router router[INET6_ROUTERS];
    struct inet6_prefix onlink[INET6_PREFIXES];
    struct inet6_server dns[INET6_DNS]; // RFC 8106
    struct inet_addr gateway;           // set by hand; used before a router heard
    uint64_t solicit_at;
    uint8_t solicits_left, hop_limit;
    uint16_t mtu;
};

struct inet_looped {
    uint16_t length;
    uint8_t packet[INET_FRAME_MAX - 14];
};

struct inet_reassembly {
    uint64_t until;               // 0: free
    uint32_t source, destination; // with id and protocol, whose fragments these are
    uint16_t id, total, received; // total 0: the last one has not come
    uint8_t protocol;
    uint64_t have[(INET_PAYLOAD_MAX / 8 + 63) / 64]; // a bit for each 8 bytes held
    uint8_t data[INET_PAYLOAD_MAX];
};

// The interfaces of one host. Through any member of it inet_send, inet_source,
// inet_payload_max and inet_is_ours see them all: what is sent leaves by the
// interface that has its source address, or else by the one whose network,
// then gateway, leads to the destination; the member asked on where nothing
// tells them apart (a broadcast, a multicast, a link-local address no one has
// been heard from). What comes in is each interface's own (inet_input): it
// takes nothing for another's address.
struct inet;
struct inet_set {
    struct inet *at[INET_INTERFACES];
    unsigned count;
};

struct inet {
    struct inet_set *set; // null: alone
    struct inet_ops ops;
    uint8_t mac[INET_MAC];
    uint32_t address, mask, gateway; // address 0: none
    // The caller's to set: the link is down. Another interface that leads
    // there is taken first.
    bool down;
    // An IPv6 address in use was taken away or ran out. The caller's to clear.
    bool lost;
    uint16_t id;
    uint32_t probing; // an address being looked for before it is taken, or 0
    bool probe_answered;
    struct inet_neighbour neighbour[INET_NEIGHBOURS];
    struct inet6 six;
    unsigned loop_first, loop_count;
    struct inet_looped loop[INET_LOOPBACK];
    struct inet_reassembly reassembly[INET_REASSEMBLIES];
    struct inet_counters count;
};

void inet_init(struct inet *s, const uint8_t mac[INET_MAC], const struct inet_ops *ops);
// Adds s to the set, or does nothing if it is there; again after inet_init,
// which takes it out of its own knowledge but not the set's. False: full.
bool inet_join(struct inet_set *set, struct inet *s);
// IPv4. Forgets every IPv4 neighbour. prefix is 0 to 32; gateway 0 is none.
void inet_configure(struct inet *s, uint32_t address, unsigned prefix, uint32_t gateway);
void inet_input(struct inet *s, const uint8_t *frame, size_t length, uint64_t now);
// IPv6: makes the link-local address, checks it, and asks for routers. Addresses
// follow from what they say. Again after the link came back, to ask once more.
void inet6_up(struct inet *s, uint64_t now);
// An address set by hand, checked before it is used; prefix is 1 to 128 and is
// taken to be on the link. False: no room, or not a unicast IPv6 address.
bool inet6_add(struct inet *s, const struct inet_addr *address, unsigned prefix, uint64_t now);
// Takes the addresses set by hand away.
void inet6_clear_static(struct inet *s);
// Makes `address` the one set by hand (prefix 0: none). Others set by hand go;
// one that is the same stays as it is, in use. False: as inet6_add.
bool inet6_static(struct inet *s, const struct inet_addr *address, unsigned prefix, uint64_t now);
// A gateway set by hand; all zero is none.
void inet6_gateway(struct inet *s, const struct inet_addr *gateway);

// Whether the address is one many share, and so never one interface's own: a
// group, everyone, or a member's subnet broadcast.
bool inet_is_shared(const struct inet *s, const struct inet_addr *address);
// Whether the address is one of the host's, in use: loopback ones are.
bool inet_is_ours(const struct inet *s, const struct inet_addr *address);
// The source address a datagram to `destination` would have.
enum inet_error inet_source(const struct inet *s, const struct inet_addr *destination,
                            struct inet_addr *source);
// The most inet_send takes for this destination.
size_t inet_payload_max(const struct inet *s, const struct inet_addr *destination);
// Sends one datagram, IPv4 ones with DF set. Held, not lost, while its neighbour
// is asked. source is null, or one of ours (inet_source).
enum inet_error inet_send(struct inet *s, uint8_t protocol, const struct inet_addr *source,
                          const struct inet_addr *destination, const uint8_t *payload,
                          size_t length, uint64_t now);
// Asks whether anyone has `address` (RFC 5227), with no sender address.
// s->probe_answered says if anyone did, or asks for it too. address 0 ends it.
void inet_probe(struct inet *s, uint32_t address);
void inet_tick(struct inet *s, uint64_t now);
uint64_t inet_deadline(const struct inet *s); // INET_NEVER: nothing to do

// The Internet checksum (RFC 1071) of data, added to `sum` from an earlier part
// of even length. Fold with inet_checksum_end.
uint32_t inet_checksum(const void *data, size_t length, uint32_t sum);
uint16_t inet_checksum_end(uint32_t sum);
