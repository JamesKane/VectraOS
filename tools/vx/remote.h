// SPDX-License-Identifier: BSD-2-Clause
// vx talking to a node (M05-1). The host user's files are in $VX_HOME, or
// ~/.config/vectra: `key`, 32 bytes, mode 0600, and `nodes`, one line a node,
//     name=<name> addr=<host>[:<port>] key=<64 hex>
#pragma once
#include <stddef.h>
#include <stdint.h>

// `vx key` and the operations of §3.2 that carry no data from the host.
// -1: argv[0] is not one of them.
int remote_command(int argc, char **argv);

// A file an update pushes.
struct remote_file {
    const char *name;
    const uint8_t *data;
    size_t size;
};
#define REMOTE_SLOT_FILES 4
extern const char *const remote_slot_files[REMOTE_SLOT_FILES];

// `settings` are "tries=N" and "mode=M", each at most once.
int remote_update(const char *node, const char *const *settings, unsigned count,
                  const struct remote_file *file, unsigned files);
int remote_update_loader(const char *node, const struct remote_file *loader);
// The host user's directory: $VX_HOME, or ~/.config/vectra.
char *remote_home(void);
// The node's `status`, or null. Good until the next call.
char *remote_status(const char *node);

// The host user's public key, making the key if there is none.
void remote_host_public(uint8_t out[32]);
// Sets a node's line in `nodes`, replacing one of the same name.
void remote_node_set(const char *name, const char *address, const uint8_t key[32]);
// A node's own key, kept under VX_HOME and made the first time, so that a node
// keeps its identity from one image to the next.
void remote_node_key(const char *name, uint8_t private[32], uint8_t public[32]);

// Refuses (die) a boot image without the remote set (remote-loop R3).
// VX_FORCE_REMOTE_SET=1 sends it anyway, for the test of the fallback.
void remote_set_check(const uint8_t *bootfs, size_t size);
// For tests of a dropped link: with VX_PAUSE=PATH, says "vx: paused" and waits
// until PATH exists.
void remote_pause(void);

// For push.c: the host user's private key (made if there is none), random
// bytes, and a node of `nodes` by name.
void remote_key(uint8_t out[32]);
void remote_random(uint8_t *out, size_t n);
void remote_find(const char *name, char **address, uint8_t key[32]);
// A TCP connection to `host[:port]`; ends the program if there is none.
int remote_dial(const char *address);
