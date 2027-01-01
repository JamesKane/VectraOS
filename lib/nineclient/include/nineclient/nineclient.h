// SPDX-License-Identifier: BSD-2-Clause
// A 9P2000 client for reading one tree (system §6; services §3.3; the Plan 9
// manual, section 5). It says what to send and what the replies mean, and does
// no I/O. Read-only: nothing here writes, creates, removes or renames.
//
// The work is jobs: list a directory, open a file, read, clunk. A job is one
// exchange at a time under a tag of its own, and NC_JOBS run at once.
//
// The server is not trusted. A message that is not a reply to something asked,
// or that says more than was asked for, ends the connection (NC_BROKEN): no
// later call does anything. Nothing of a refused message reaches the caller.
//
// Errors are node_error values.
#pragma once
#include <ninep/ninep.h>
#include <node/node.h>

#define NC_MSIZE 8192u
#define NC_IO (NC_MSIZE - NINEP_IOHDR) // most bytes of one read
#define NC_JOBS 4
#define NC_FIDS 256       // fid 0 is the root
#define NC_PATH 1024u     // bytes of a path, '/' between the names
#define NC_DIR_MAX 32768u // bytes of one directory's entries

enum nc_op : uint8_t { NC_LIST, NC_OPEN, NC_READ, NC_CLUNK };

struct nc_done {
    enum nc_op op;
    uint64_t ctx;         // the caller's
    int32_t error;        // 0, or a node_error
    uint32_t fid;         // NC_OPEN: the open file
    struct ninep_qid qid; // NC_OPEN
    // NC_LIST: whole stat entries, each checked. NC_READ: the bytes. Good until
    // the next call.
    const uint8_t *data;
    size_t length;
};

enum nc_result {
    NC_MORE,     // taken; nothing is done yet
    NC_DONE,     // *done has a job's end
    NC_ATTACHED, // the version is agreed and fid 0 is the root: jobs may start
    NC_BROKEN,   // not what a server says: the connection is over
};

struct nc_job {
    uint8_t state; // 0: free
    bool sent;
    uint64_t since; // when sent, by nc_since; 0: not yet stamped
    enum nc_op op;
    uint32_t fid, count;
    uint64_t ctx, offset;
    int32_t error; // of a job that is clunking after failing
    struct ninep_qid qid;
    uint16_t path_length, names;
    char path[NC_PATH];
    size_t length; // of dir
    uint8_t dir[NC_DIR_MAX];
};

struct nc {
    uint8_t state;
    bool sent;      // of the version or the attach
    uint64_t since; // of the version or the attach
    uint32_t msize;
    struct ninep_qid root;
    uint64_t fids[NC_FIDS / 64];   // in use
    uint64_t clunks[NC_FIDS / 64]; // waiting for a job
    struct nc_job job[NC_JOBS];
};

void nc_init(struct nc *c);
// The next message to send, into out (NC_MSIZE bytes): its length, 0 when there
// is none now.
size_t nc_next(struct nc *c, uint8_t *out);
// One whole message from the server.
[[nodiscard]] enum nc_result nc_receive(struct nc *c, const uint8_t *message, size_t n,
                                        struct nc_done *done);
bool nc_ready(const struct nc *c);   // attached, not broken
bool nc_waiting(const struct nc *c); // the server owes a reply
// A job needs a message no msize of the server's holds: the connection is over.
bool nc_broken(const struct nc *c);
// When the oldest message still unanswered was sent, or UINT64_MAX. The client
// has no clock: what was sent since the last call is taken as sent now (not 0).
// Each message is timed by itself, so one held back is not hidden by others.
uint64_t nc_since(struct nc *c, uint64_t now);

// Each starts a job. False: none is free now, the client is not ready, or the
// path is longer than NC_PATH or deeper than NINEP_WALK_MAX. path is names with
// '/' between them, empty for the root.
bool nc_list(struct nc *c, const char *path, size_t n, uint64_t ctx);
bool nc_open(struct nc *c, const char *path, size_t n, uint64_t ctx);
// count is cut to NC_IO. fid is one NC_OPEN gave.
bool nc_read(struct nc *c, uint32_t fid, uint64_t offset, uint32_t count, uint64_t ctx);
// Lets an open file go: now, or when a job is free.
void nc_clunk(struct nc *c, uint32_t fid);
