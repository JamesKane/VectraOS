// SPDX-License-Identifier: BSD-2-Clause
// The block class (drivers §3.9, §3.10): a disk by port sessions. info: sectors,
// the sector's size, BLOCK_F_*. A request's offset is a sector, its length a
// whole number of sectors; a flush has neither.
#pragma once
#include <port/kit.h>

#define BLOCK_OP_READ 1u
#define BLOCK_OP_WRITE 2u
#define BLOCK_OP_FLUSH 3u
#define BLOCK_F_READ_ONLY 1u
#define BLOCK_F_FLUSH 2u // it has a write cache
// A request's allowance: 30 s, and a second for each MiB at the device.
#define BLOCK_ALLOW_NS UINT64_C(30000000000)
#define BLOCK_PER_MIB_NS UINT64_C(1000000000)

// What a request is refused with before the device sees it, or 0.
static inline int32_t block_check(const struct port_io *io, uint64_t sectors, uint32_t sector_size,
                                  uint64_t flags)
{
    if (io->op == BLOCK_OP_FLUSH)
        return io->length ? PORT_ERROR_INVALID : 0;
    if (io->op != BLOCK_OP_READ && io->op != BLOCK_OP_WRITE)
        return PORT_ERROR_UNSUPPORTED;
    uint64_t count = io->length / sector_size;
    if (!io->length || io->length % sector_size || io->offset > sectors ||
        count > sectors - io->offset)
        return PORT_ERROR_INVALID;
    if (io->op == BLOCK_OP_WRITE && flags & BLOCK_F_READ_ONLY)
        return PORT_ERROR_UNSUPPORTED;
    return 0;
}
