// SPDX-License-Identifier: BSD-2-Clause
// UDP (RFC 768) over inet: the header and its checksum. Which port is whose is
// the caller's.
#pragma once
#include <inet/inet.h>

#define INET_UDP_MAX (INET_PAYLOAD_MAX - 8)

struct inet_udp {
    uint16_t source_port, destination_port;
    const uint8_t *data;
    size_t length;
};

// The datagram in `payload`, as delivered for INET_PROTO_UDP. False if it is
// short or its checksum is wrong (a checksum of 0 means none).
bool inet_udp_parse(uint32_t source, uint32_t destination, const uint8_t *payload, size_t length,
                    struct inet_udp *out);
enum inet_error inet_udp_send(struct inet *s, uint16_t source_port, uint32_t destination,
                              uint16_t destination_port, const void *data, size_t length,
                              uint64_t now);

// The checksum of a UDP or TCP segment with its pseudo-header.
uint16_t inet_transport_checksum(uint8_t protocol, uint32_t source, uint32_t destination,
                                 const uint8_t *segment, size_t length);
