// SPDX-License-Identifier: BSD-2-Clause
// vx as the other end of a node's `import` (services §3.3): a directory of the
// host's, read-only, served as 9P2000 behind the same handshake, as responder.
// Only the named node's key is let in, and the node trusts this host by its key.
#pragma once
#include <stdint.h>
#include <noise/noise.h>

// `vx serve NODE DIR [ADDRESS:]PORT`. argv[0] is "serve".
int serve_command(int argc, char **argv);

// A listening socket at address (loopback when null) and port (0: any, and then
// *port is the one taken).
int serve_listen(const char *address, uint16_t *port);
// Serves dir to the node on each connection to the socket, for ever. drop_on,
// when not null, is a file whose read closes the connection unanswered: for the
// test of a lost peer. With release, no connection after that one is answered
// until there is a file of that name.
[[noreturn]] void serve_run(int listener, const uint8_t node[NOISE_KEY], const char *dir,
                            const char *drop_on, const char *release);
