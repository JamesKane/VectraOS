// SPDX-License-Identifier: BSD-2-Clause
// A remote tree, served as a directory of a node tree (services §3.3 "Import").
// Read-only. A directory is listed anew for each walk through it and each
// readdir from its start; a file is opened for each fid that reads it, so a
// stream keeps its place. Calls are held while the server is asked.
//
// With no connection the directory stays, its contents go, and every held call
// and every fid on what went answers disconnected. A new connection fills it
// again.
//
// One thread, the tree's. The caller owns the connection: it sends what
// nc_next gives after `kick`, and hands each finished job to ni_done. None of
// that may be done from `kick` itself.
#pragma once
#include <nineclient/nineclient.h>
#include <node/tree.h>

#define NI_NODES 1024u // of one import; what is past it is not shown

struct ni_config {
    struct nodetree_heap heap;
    void (*kick)(void *ctx); // a job was begun: there is something to send
    void *ctx;
};

struct ni;

// Adds `name` under parent, empty and disconnected. Null: no memory, or the
// name is taken.
struct ni *ni_new(const struct ni_config *config, struct nodetree *tree, struct treenode *parent,
                  const char *name);
// The client is attached: the tree is its server's now.
void ni_connected(struct ni *ni, struct nc *client);
// A job of that client has ended.
void ni_done(struct ni *ni, const struct nc_done *done);
// The connection is gone; the client is not used again.
void ni_lost(struct ni *ni);
// Takes the directory out of the tree. ni is not used again.
void ni_remove(struct ni *ni);
