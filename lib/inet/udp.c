// SPDX-License-Identifier: BSD-2-Clause
#include <inet/udp.h>
#include <rt/string.h>

#include "bytes.h"

uint16_t inet_transport_checksum(uint8_t protocol, uint32_t source, uint32_t destination,
                                 const uint8_t *segment, size_t length)
{
    uint8_t pseudo[12];
    put_be32(pseudo, source);
    put_be32(pseudo + 4, destination);
    pseudo[8] = 0;
    pseudo[9] = protocol;
    put_be16(pseudo + 10, (uint16_t)length);
    return inet_checksum_end(
        inet_checksum(segment, length, inet_checksum(pseudo, sizeof pseudo, 0)));
}

bool inet_udp_parse(uint32_t source, uint32_t destination, const uint8_t *payload, size_t length,
                    struct inet_udp *out)
{
    if (length < 8)
        return false;
    size_t total = be16(payload + 4);
    if (total < 8 || total > length)
        return false;
    if (be16(payload + 6) &&
        inet_transport_checksum(INET_PROTO_UDP, source, destination, payload, total) != 0)
        return false;
    *out = (struct inet_udp){.source_port = be16(payload),
                             .destination_port = be16(payload + 2),
                             .data = payload + 8,
                             .length = total - 8};
    return true;
}

enum inet_error inet_udp_send(struct inet *s, uint16_t source_port, uint32_t destination,
                              uint16_t destination_port, const void *data, size_t length,
                              uint64_t now)
{
    if (length > INET_UDP_MAX)
        return INET_TOO_BIG;
    uint8_t d[INET_PAYLOAD_MAX];
    put_be16(d, source_port);
    put_be16(d + 2, destination_port);
    put_be16(d + 4, (uint16_t)(8 + length));
    put_be16(d + 6, 0);
    if (length)
        memcpy(d + 8, data, length);
    uint16_t sum = inet_transport_checksum(INET_PROTO_UDP, s->address, destination, d, 8 + length);
    put_be16(d + 6, sum ? sum : 0xffff);
    return inet_send(s, INET_PROTO_UDP, destination, d, 8 + length, now);
}
