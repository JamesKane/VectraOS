// SPDX-License-Identifier: BSD-2-Clause
// One connection's 9P2000 server over one exported tree (system §6; services
// §3.3). Every export of M5 is read-only: nothing here writes, creates, removes
// or renames, and there is no such call to ask for.
//
// The caller has a node on the tree's root, made so that it can only read. It
// gives one whole message at a time, and gets a reply, or a call to make on the
// tree, whose answer it gives back. Messages are served one at a time: the next
// is given after the reply. Nothing here waits on a node, so a Tflush finds its
// request answered.
//
// A client's names never leave the tree: ".." is worked out here, from the
// fid's path, and asked for as a walk from the root; ".." at the root stays.
#pragma once
#include <ninep/ninep.h>
#include <node/node.h>

#define NX_MSIZE 8192u
#define NX_FIDS 64
#define NX_DEPTH 16    // names from the root
#define NX_PATH 256    // bytes of a fid's path
#define NX_ENTRIES 32u // asked of one readdir

enum nx_call {
    NX_WALK,    // from `node`, by `names`, binding `to`
    NX_STAT,    // of `node`
    NX_READ,    // of `node` at `offset`, at most `count`
    NX_READDIR, // of `node` after `cursor`, at most `count` entries
};

struct nx_request {
    enum nx_call call;
    uint32_t node, to;
    uint16_t nnames;
    struct ninep_str names[NX_DEPTH];
    uint64_t offset, cursor;
    uint32_t count;
};

struct nx_entry {
    struct ninep_str name;
    struct ninep_qid qid;
    uint64_t length;
    uint32_t mtime; // seconds
};

struct nx_answer {
    int32_t error; // 0, a node_error, or a kernel status negated
    // NX_WALK: the qid of the node reached, when there were names.
    // NX_STAT: entry. NX_READ: data and length. NX_READDIR: entries.
    struct ninep_qid qid;
    struct nx_entry entry;
    const uint8_t *data;
    size_t length;
    struct nx_entry entries[NX_ENTRIES];
    uint32_t count;
};

struct nx_config {
    // A number for a node a walk is to bind, 0 when there are none left; and
    // the end of one, bound or not.
    uint32_t (*node_new)(void *ctx);
    void (*node_drop)(void *ctx, uint32_t node);
    void *ctx;
};

struct nx_fid {
    bool used, open;
    uint32_t fid, node;
    struct ninep_qid qid;
    uint64_t offset, cursor; // of a directory being read
    uint16_t length;         // of path
    char path[NX_PATH];      // from the root, '/' between the names
};

struct nx {
    struct nx_config config;
    uint32_t root;
    struct ninep_qid root_qid;
    uint32_t msize; // 0 until a Tversion
    struct nx_fid fid[NX_FIDS];

    // The request being served.
    bool calling;
    uint8_t type;
    uint16_t tag;
    uint32_t slot, count;
    struct {
        uint32_t newfid, node, to;
        uint16_t nwname, done, length, next_length;
        struct ninep_str name[NINEP_WALK_MAX]; // into names
        struct ninep_qid qid[NINEP_WALK_MAX];
        char names[NX_PATH * 2];
        char path[NX_PATH], next[NX_PATH];
    } walk;
};

enum nx_step {
    NX_REPLY, // out has it, *length long
    NX_CALL,  // make the call in *request, then nx_answer
    NX_CLOSE, // not 9P as a client speaks it: the connection is over
};

// out has NX_MSIZE bytes in both.
void nx_init(struct nx *x, const struct nx_config *config, uint32_t root, struct ninep_qid qid);
enum nx_step nx_message(struct nx *x, const uint8_t *message, size_t n, uint8_t *out,
                        size_t *length, struct nx_request *request);
enum nx_step nx_answer(struct nx *x, const struct nx_answer *a, uint8_t *out, size_t *length,
                       struct nx_request *request);
// Drops every fid's node, but not the root's.
void nx_reset(struct nx *x);
