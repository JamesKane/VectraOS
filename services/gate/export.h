// SPDX-License-Identifier: BSD-2-Clause
// `export` (services §3.3; system §6): a tree gate was given for the purpose,
// served to a host over its session as 9P2000, read-only.
//
// What can be exported is what gate's manifest mounts at /export/<name>, and
// nothing else: the list is fixed with the image. Every listed key may ask for
// any of them. No other mount of gate's (the node files, factotum, net, the
// launcher, esp) is reachable from here: the names of the request are looked up
// among the export links alone.
#pragma once
#include "transfer.h"

void export_init(struct ns *ns); // finds the /export mounts
void export_mend(struct ns *ns); // attaches them, and again when one is lost

void export_request(struct conn *c, const struct gw_request *r);
// False: this connection has no export.
bool export_data(struct conn *c, const uint8_t *data, size_t n);
bool export_end(struct conn *c);
bool export_may_read(const struct conn *c);
void export_wrote(struct conn *c);
void export_closed(struct conn *c);
