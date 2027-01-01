// SPDX-License-Identifier: BSD-2-Clause
// net's grant words (services §3.1): `dial [proto!host!port]`, `listen [port]`
// and `inspect`. The word after dial or listen is its pattern unless it is dial
// or listen again; it is never taken as a word of its own. No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum inet_scope { INET_SCOPE_DIAL, INET_SCOPE_LISTEN, INET_SCOPE_INSPECT };

// The word at *at, which is moved past it; null at the end.
typedef const char *inet_scope_word(const void *ctx, size_t *at);

// Whether the words allow `what`, of this address and port (0 for inspect).
bool inet_scope_permits(inet_scope_word *next, const void *ctx, enum inet_scope what,
                        uint32_t address, uint16_t port);
