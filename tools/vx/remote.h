// SPDX-License-Identifier: BSD-2-Clause
// vx talking to a node (M05-1). The host user's files are in $VX_HOME, or
// ~/.config/vectra: `key`, 32 bytes, mode 0600, and `nodes`, one line a node,
//     name=<name> addr=<host>[:<port>] key=<64 hex>
#pragma once
#include <stdint.h>

// `vx key` and the operations of §3.2 that carry no data from the host.
// -1: argv[0] is not one of them.
int remote_command(int argc, char **argv);

// The host user's public key, making the key if there is none.
void remote_host_public(uint8_t out[32]);
// Sets a node's line in `nodes`, replacing one of the same name.
void remote_node_set(const char *name, const char *address, const uint8_t key[32]);

// For push.c: the host user's private key (made if there is none), random
// bytes, and a node of `nodes` by name.
void remote_key(uint8_t out[32]);
void remote_random(uint8_t *out, size_t n);
void remote_find(const char *name, char **address, uint8_t key[32]);
