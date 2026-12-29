// SPDX-License-Identifier: BSD-2-Clause
// The client's side of Node, below namespaces: a batch is built in place and
// sent as one call. The builder holds the operations; strings, byte and value
// pointers given to it are not copied and must last until the call is made.
#pragma once
#include <node/node.h>

enum { NODE_BUILDER_NAMES = 64 }; // names of all the walks of one batch

struct node_builder {
    uint32_t count, names;
    bool full; // an operation or a name did not fit: nothing will be sent
    struct node_op op[NODE_MAX_OPS];
    union node_op_args {
        struct node_op_walk walk;
        struct node_op_stat stat;
        struct node_op_readdir readdir;
        struct node_op_read read;
        struct node_op_write write;
        struct node_op_create create;
        struct node_op_remove remove;
        struct node_op_rename rename;
        struct node_op_setstat setstat;
        struct node_op_setattr setattr;
        struct node_op_delattr delattr;
        struct node_op_sync sync;
        struct node_op_watch watch;
        struct node_op_export export;
        struct node_op_attenuate attenuate;
        struct node_op_clunk clunk;
    } arg[NODE_MAX_OPS];
    struct wire_string name[NODE_BUILDER_NAMES];
};

// Empties it. A builder is not copied: its operations point into it.
void node_build(struct node_builder *b);

// path is names with '/' between them, already clean; empty walks nowhere,
// which copies the fid.
void node_build_walk(struct node_builder *b, uint32_t from, uint32_t to, const char *path);
void node_build_stat(struct node_builder *b, uint32_t fid, uint32_t fields);
void node_build_readdir(struct node_builder *b, uint32_t fid, uint64_t cursor, uint32_t max,
                        uint32_t fields);
void node_build_read(struct node_builder *b, uint32_t fid, uint64_t offset, uint32_t max,
                     uint32_t flags);
void node_build_write(struct node_builder *b, uint32_t fid, uint64_t offset, const void *data,
                      size_t size, uint32_t flags);
void node_build_create(struct node_builder *b, uint32_t dir, uint32_t to, const char *name,
                       enum node_kind kind, bool exclusive);
void node_build_remove(struct node_builder *b, uint32_t fid);
void node_build_rename(struct node_builder *b, uint32_t fid, uint32_t newdir, const char *name,
                       bool replace);
// A null argument leaves that as it is.
void node_build_setstat(struct node_builder *b, uint32_t fid, const char *name,
                        const int64_t *mtime, const uint64_t *size);
void node_build_setattr(struct node_builder *b, uint32_t fid, const char *name,
                        const struct node_value *value);
void node_build_delattr(struct node_builder *b, uint32_t fid, const char *name);
void node_build_sync(struct node_builder *b, uint32_t fid);
void node_build_watch(struct node_builder *b, uint32_t fid, uint64_t since);
void node_build_export(struct node_builder *b, uint32_t fid);
void node_build_attenuate(struct node_builder *b, uint32_t fid, uint32_t rights);
void node_build_clunk(struct node_builder *b, uint32_t fid);

// Sends the batch and waits, or does not; as node_batch and node_batch_start.
// A builder that is full answers -VX_LIMIT.
int32_t node_build_call(struct node_builder *b, struct wire_client *client,
                        struct wire_message *buffer, const struct node_batch_reply **reply,
                        uint64_t deadline);
int32_t node_build_start(struct node_builder *b, struct wire_client *client, uint64_t deadline,
                         struct wire_call *call);

// What a server said of the batch b, which it is not trusted to have run as
// sent: 0 if there is no failure and there is one result for each operation,
// each its operation's, so that results[i] may be read as b's i-th; the
// failure's error; or NODE_ERROR_IO for a reply that is neither. A caller reads
// no result of a reply this did not pass.
int32_t node_reply_check(const struct node_builder *b, const struct node_batch_reply *reply);

// The error that ended a batch, or 0 if every operation ran.
static inline int32_t node_reply_error(const struct node_batch_reply *reply)
{
    return reply->failure ? (int32_t)reply->failure->code : 0;
}
