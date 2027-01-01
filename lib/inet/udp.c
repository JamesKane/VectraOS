// SPDX-License-Identifier: BSD-2-Clause
#include <inet/udp.h>
#include <rt/string.h>

#include "bytes.h"

uint16_t inet_transport_checksum(uint8_t protocol, const struct inet_addr *source,
                                 const struct inet_addr *destination, const uint8_t *segment,
                                 size_t length)
{
    uint8_t pseudo[40] = {0};
    size_t n;
    if (inet_addr_is_v4(destination)) {
        memcpy(pseudo, source->b + 12, 4);
        memcpy(pseudo + 4, destination->b + 12, 4);
        pseudo[9] = protocol;
        put_be16(pseudo + 10, (uint16_t)length);
        n = 12;
    } else { // RFC 8200 §8.1
        memcpy(pseudo, source->b, 16);
        memcpy(pseudo + 16, destination->b, 16);
        put_be32(pseudo + 32, (uint32_t)length);
        pseudo[39] = protocol;
        n = 40;
    }
    return inet_checksum_end(inet_checksum(segment, length, inet_checksum(pseudo, n, 0)));
}

bool inet_udp_parse(const struct inet_addr *source, const struct inet_addr *destination,
                    const uint8_t *payload, size_t length, struct inet_udp *out)
{
    if (length < 8)
        return false;
    size_t total = be16(payload + 4);
    if (total < 8 || total > length)
        return false;
    // IPv6 requires one (RFC 8200 §8.1).
    if (!be16(payload + 6) && !inet_addr_is_v4(destination))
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

enum inet_error inet_udp_send(struct inet *s, uint16_t source_port, const struct inet_addr *source,
                              const struct inet_addr *destination, uint16_t destination_port,
                              const void *data, size_t length, uint64_t now)
{
    if (length > inet_payload_max(s, destination) - 8)
        return INET_TOO_BIG;
    struct inet_addr from;
    if (source) {
        from = *source;
    } else {
        enum inet_error e = inet_source(s, destination, &from);
        if (e)
            return e;
    }
    uint8_t d[INET_PAYLOAD_MAX];
    put_be16(d, source_port);
    put_be16(d + 2, destination_port);
    put_be16(d + 4, (uint16_t)(8 + length));
    put_be16(d + 6, 0);
    if (length)
        memcpy(d + 8, data, length);
    uint16_t sum = inet_transport_checksum(INET_PROTO_UDP, &from, destination, d, 8 + length);
    put_be16(d + 6, sum ? sum : 0xffff);
    return inet_send(s, INET_PROTO_UDP, &from, destination, d, 8 + length, now);
}
