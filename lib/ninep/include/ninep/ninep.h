// SPDX-License-Identifier: BSD-2-Clause
// 9P2000 on the wire (system §6; the Plan 9 manual, section 5): size[4] type[1]
// tag[2] and the fields of the type, numbers little-endian. A message is taken
// only if it is exactly one message: a wrong size, bytes left over, more than 16
// walk names, an unknown type, or a string with a NUL or that is not UTF-8
// refuse it. Decoded strings and data point into the caller's buffer. No I/O.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define NINEP_VERSION "9P2000"
#define NINEP_NOTAG 0xffffu
#define NINEP_NOFID UINT32_MAX
#define NINEP_WALK_MAX 16
#define NINEP_MSIZE_MIN 256u
#define NINEP_HEADER 7u // size, type, tag
#define NINEP_IOHDR 24u // a read or write carries at most msize less this

enum ninep_type : uint8_t {
    NINEP_TVERSION = 100,
    NINEP_RVERSION,
    NINEP_TAUTH,
    NINEP_RAUTH,
    NINEP_TATTACH,
    NINEP_RATTACH,
    NINEP_RERROR = 107, // there is no Terror
    NINEP_TFLUSH,
    NINEP_RFLUSH,
    NINEP_TWALK,
    NINEP_RWALK,
    NINEP_TOPEN,
    NINEP_ROPEN,
    NINEP_TCREATE,
    NINEP_RCREATE,
    NINEP_TREAD,
    NINEP_RREAD,
    NINEP_TWRITE,
    NINEP_RWRITE,
    NINEP_TCLUNK,
    NINEP_RCLUNK,
    NINEP_TREMOVE,
    NINEP_RREMOVE,
    NINEP_TSTAT,
    NINEP_RSTAT,
    NINEP_TWSTAT,
    NINEP_RWSTAT,
};

// Qid types and the mode bit of a directory.
#define NINEP_QTDIR 0x80u
#define NINEP_QTFILE 0x00u
#define NINEP_DMDIR 0x80000000u
// Topen's mode.
#define NINEP_OREAD 0u

struct ninep_str {
    const char *s;
    uint16_t n;
};

struct ninep_qid {
    uint8_t type;
    uint32_t version;
    uint64_t path;
};

struct ninep_stat {
    uint16_t type;
    uint32_t dev;
    struct ninep_qid qid;
    uint32_t mode, atime, mtime;
    uint64_t length;
    struct ninep_str name, uid, gid, muid;
};

// One message; the fields that its type has are the ones used.
struct ninep_msg {
    uint8_t type;
    uint16_t tag, oldtag;
    uint32_t fid, afid, newfid;
    uint32_t msize, iounit, perm, count;
    uint64_t offset;
    uint8_t mode;
    struct ninep_str version, uname, aname, name, ename;
    uint16_t nwname, nwqid;
    struct ninep_str wname[NINEP_WALK_MAX];
    struct ninep_qid wqid[NINEP_WALK_MAX];
    struct ninep_qid qid; // Rauth's aqid too
    struct ninep_stat stat;
    const uint8_t *data; // Rread and Twrite: count bytes
};

enum ninep_result {
    NINEP_OK,
    NINEP_UNKNOWN, // well framed, of a type there is not: type and tag are set
    NINEP_BAD,     // not a message
};

// The length of the message at the start of a stream of which `have` bytes are
// here: 0 more is needed, -1 its size is out of bounds (the stream is over).
int64_t ninep_frame(const uint8_t *data, size_t have, uint32_t msize);
// data is exactly one message.
[[nodiscard]] enum ninep_result ninep_decode(const uint8_t *data, size_t n, struct ninep_msg *m);
// The message's length, or 0 if it does not fit or cannot be said. Rread's and
// Twrite's data may already be where they go (NINEP_RREAD_DATA).
size_t ninep_encode(const struct ninep_msg *m, uint8_t *out, size_t capacity);
#define NINEP_RREAD_DATA (NINEP_HEADER + 4u)

// A directory entry, and Rstat's: size[2] and the fields. A read of a directory
// is whole entries, one after another. encode: its length, 0 if it does not
// fit. decode: the bytes of the entry at the start of data, 0 if there is none.
size_t ninep_stat_encode(const struct ninep_stat *s, uint8_t *out, size_t capacity);
size_t ninep_stat_decode(const uint8_t *data, size_t n, struct ninep_stat *s);
