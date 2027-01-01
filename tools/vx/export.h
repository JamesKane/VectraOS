// SPDX-License-Identifier: BSD-2-Clause
// vx as the 9P client of a node's export (system §6; services §3.3).
#pragma once
#include <ninep/ninep.h>
#include "remote.h"

// `vx export NODE TREE ls|cat|stat [PATH]`. argv[0] is "export".
int export_command(int argc, char **argv);

// A session on an export, for the command and for the boot test.
struct export_client;
// Null: the node refused, and has been heard on stderr. The 9P version is done
// and fid 0 is attached.
struct export_client *export_open(const char *node, const char *tree);
// Sends m and gives the reply, whose strings and data last until the next call.
const struct ninep_msg *export_call(struct export_client *e, struct ninep_msg m);
// Walks fid 0 to newfid by path's names; false: not all of them were reached.
bool export_walk(struct export_client *e, uint32_t newfid, const char *path);
void export_close(struct export_client *e);
