// SPDX-License-Identifier: BSD-2-Clause
// Building batches (system §4.2).
#include <node/client.h>
#include <rt/string.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

void node_build(struct node_builder *b)
{
    b->count = b->names = 0;
    b->full = false;
}

// The next operation and its arguments, or null if there are MAX_OPS already.
static union node_op_args *next(struct node_builder *b, uint64_t tag)
{
    if (b->count == NODE_MAX_OPS) {
        b->full = true;
        return nullptr;
    }
    union node_op_args *a = &b->arg[b->count];
    b->op[b->count++] = (struct node_op){.tag = tag, .body = a};
    return a;
}

static struct wire_string text(const char *s)
{
    return s ? (struct wire_string){strlen(s), s} : (struct wire_string){};
}

void node_build_walk(struct node_builder *b, uint32_t from, uint32_t to, const char *path)
{
    uint32_t first = b->names;
    while (*path) {
        size_t n = 0;
        while (path[n] && path[n] != '/')
            n++;
        if (n && b->names == NODE_BUILDER_NAMES) {
            b->full = true;
            return;
        }
        if (n)
            b->name[b->names++] = (struct wire_string){n, path};
        path += n + (path[n] == '/');
    }
    union node_op_args *a = next(b, NODE_OP_WALK);
    if (a)
        a->walk = (struct node_op_walk){from, to, {b->names - first, b->name + first}};
}

#define BUILD(TAG, field, ...)                                                                     \
    do {                                                                                           \
        union node_op_args *a_ = next(b, TAG);                                                     \
        if (a_)                                                                                    \
            a_->field = (struct node_op_##field){__VA_ARGS__};                                     \
    } while (0)

void node_build_stat(struct node_builder *b, uint32_t fid, uint32_t fields)
{
    BUILD(NODE_OP_STAT, stat, fid, fields);
}

void node_build_readdir(struct node_builder *b, uint32_t fid, uint64_t cursor, uint32_t max,
                        uint32_t fields)
{
    BUILD(NODE_OP_READDIR, readdir, fid, cursor, max, fields);
}

void node_build_read(struct node_builder *b, uint32_t fid, uint64_t offset, uint32_t max,
                     uint32_t flags)
{
    BUILD(NODE_OP_READ, read, fid, offset, max, flags);
}

void node_build_write(struct node_builder *b, uint32_t fid, uint64_t offset, const void *data,
                      size_t size, uint32_t flags)
{
    BUILD(NODE_OP_WRITE, write, fid, offset, {size, size ? data : ""}, flags);
}

void node_build_create(struct node_builder *b, uint32_t dir, uint32_t to, const char *name,
                       enum node_kind kind, bool exclusive)
{
    BUILD(NODE_OP_CREATE, create, dir, to, text(name), kind, exclusive);
}

void node_build_remove(struct node_builder *b, uint32_t fid)
{
    BUILD(NODE_OP_REMOVE, remove, fid);
}

void node_build_rename(struct node_builder *b, uint32_t fid, uint32_t newdir, const char *name,
                       bool replace)
{
    BUILD(NODE_OP_RENAME, rename, fid, newdir, text(name), replace);
}

void node_build_setstat(struct node_builder *b, uint32_t fid, const char *name,
                        const int64_t *mtime, const uint64_t *size)
{
    BUILD(NODE_OP_SETSTAT, setstat, fid, text(name), mtime, size);
}

void node_build_setattr(struct node_builder *b, uint32_t fid, const char *name,
                        const struct node_value *value)
{
    BUILD(NODE_OP_SETATTR, setattr, fid, text(name), *value);
}

void node_build_delattr(struct node_builder *b, uint32_t fid, const char *name)
{
    BUILD(NODE_OP_DELATTR, delattr, fid, text(name));
}

void node_build_sync(struct node_builder *b, uint32_t fid)
{
    BUILD(NODE_OP_SYNC, sync, fid);
}

void node_build_watch(struct node_builder *b, uint32_t fid, uint64_t since)
{
    BUILD(NODE_OP_WATCH, watch, fid, since);
}

void node_build_export(struct node_builder *b, uint32_t fid)
{
    BUILD(NODE_OP_EXPORT, export, fid);
}

void node_build_attenuate(struct node_builder *b, uint32_t fid, uint32_t rights)
{
    BUILD(NODE_OP_ATTENUATE, attenuate, fid, rights);
}

void node_build_clunk(struct node_builder *b, uint32_t fid)
{
    BUILD(NODE_OP_CLUNK, clunk, fid);
}

int32_t node_build_call(struct node_builder *b, struct wire_client *client,
                        struct wire_message *buffer, const struct node_batch_reply **reply,
                        uint64_t deadline)
{
    *reply = nullptr;
    if (b->full)
        return -(int32_t)VX_LIMIT;
    struct node_batch_request request = {{b->count, b->op}};
    return node_batch(client, &request, buffer, reply, deadline);
}

int32_t node_reply_check(const struct node_builder *b, const struct node_batch_reply *reply)
{
    if (reply->failure)
        return reply->failure->code ? (int32_t)reply->failure->code : NODE_ERROR_IO;
    if (reply->results.count != b->count)
        return NODE_ERROR_IO;
    for (uint32_t i = 0; i < b->count; i++) {
        // An outcome's case is its operation's, by number (node.idl).
        if (reply->results.data[i].tag != b->op[i].tag)
            return NODE_ERROR_IO;
    }
    return 0;
}

int32_t node_build_start(struct node_builder *b, struct wire_client *client, uint64_t deadline,
                         struct wire_call *call)
{
    *call = (struct wire_call){};
    if (b->full)
        return -(int32_t)VX_LIMIT;
    struct node_batch_request request = {{b->count, b->op}};
    return node_batch_start(client, &request, deadline, call);
}
