// SPDX-License-Identifier: BSD-2-Clause
// net's grant words (services §3.1): `dial [proto!host!port]`, `listen [port]`,
// `inspect` and `admin`. The word after dial or listen is its pattern unless it is dial
// or listen again; it is never taken as a word of its own. No I/O.
#pragma once
#include <inet/addr.h>

enum inet_scope { INET_SCOPE_DIAL, INET_SCOPE_LISTEN, INET_SCOPE_INSPECT, INET_SCOPE_ADMIN };

// The word at *at, which is moved past it; null at the end.
typedef const char *inet_scope_word(const void *ctx, size_t *at);

// Whether the words allow `what`: to dial `proto` ("tcp" or "udp") at this
// address and port, the address written as inet_addr_format writes it; to listen
// on the port. The rest say nothing of an address (null, 0).
bool inet_scope_permits(inet_scope_word *next, const void *ctx, enum inet_scope what,
                        const char *proto, const struct inet_addr *address, uint16_t port);
