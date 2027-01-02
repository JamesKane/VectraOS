// SPDX-License-Identifier: BSD-2-Clause
// What may be written (M07-1 §3.3). The disk holds other systems: anything that
// is not plainly right leaves it read-only.
#include <nvme/nvme.h>
#include <rt/string.h>
#include <slot/slot.h>

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t get64(const uint8_t *p)
{
    return get32(p) | (uint64_t)get32(p + 4) << 32;
}

bool nvme_gate_admin(const uint8_t sqe[NVME_SQE])
{
    // Neither fused nor SGLs.
    if (sqe[1])
        return false;
    switch (sqe[0]) {
    case NVME_ADMIN_IDENTIFY:
    case NVME_ADMIN_CREATE_CQ:
    case NVME_ADMIN_CREATE_SQ:
        return true;
    case NVME_ADMIN_SET_FEATURES:
        // The number of queues, not saved, and no other feature.
        return get32(sqe + 40) == NVME_FEATURE_QUEUES && !get32(sqe + 44);
    default:
        return false;
    }
}

static bool covered(const struct nvme_gate *g, uint64_t first, uint64_t count)
{
    for (unsigned i = 0; i < g->ranges && i < NVME_RANGES; i++) {
        // Never first + count, which can wrap.
        if (first >= g->range[i].first && first <= g->range[i].last &&
            count - 1 <= g->range[i].last - first)
            return true;
    }
    return false;
}

bool nvme_gate_io(const struct nvme_gate *g, const uint8_t sqe[NVME_SQE], uint32_t block_size,
                  uint32_t length)
{
    uint8_t opcode = sqe[0];
    uint32_t nsid = get32(sqe + 4);
    // Neither fused nor SGLs, and no metadata.
    if (sqe[1] || get64(sqe + 16) || nsid != g->nsid)
        return false;
    if (opcode == NVME_IO_FLUSH)
        return g->ranges && !g->dry && !length;
    if (opcode != NVME_IO_READ && opcode != NVME_IO_WRITE)
        return false;
    uint64_t lba = get64(sqe + 40);
    uint32_t cdw12 = get32(sqe + 48);
    uint64_t count = (uint64_t)(cdw12 & 0xffff) + 1;
    if ((cdw12 & 0xffff0000u) || get32(sqe + 52) || get32(sqe + 56) || get32(sqe + 60) ||
        !block_size || count * block_size != length)
        return false;
    return opcode == NVME_IO_READ || (!g->dry && covered(g, lba, count));
}

// ---- choosing ----

#define HEADER_AT 0
#define TABLE_AT 4096u
#define COPY_BYTES (4096u + SLOT_GPT_TABLE_MAX)

struct copy {
    struct slot_gpt gpt;
    const uint8_t *header, *table;
    uint32_t blocks; // of the array
};

static const char *read_copy(nvme_read_fn *read, void *ctx, uint32_t bs, uint64_t blocks,
                             uint64_t at, uint64_t other, uint8_t *into, struct copy *out)
{
    memset(into, 0, COPY_BYTES);
    if (!read(ctx, at, 1, into + HEADER_AT))
        return "its partition table cannot be read";
    if (!slot_gpt_header(into + HEADER_AT, bs, at, blocks - 1, &out->gpt) ||
        get64(into + HEADER_AT + 32) != other)
        return "a copy of its partition table is damaged";
    out->blocks = slot_gpt_blocks(&out->gpt, bs);
    if ((uint64_t)out->blocks * bs > SLOT_GPT_TABLE_MAX)
        return "its partition table is too long";
    if (!read(ctx, out->gpt.table, out->blocks, into + TABLE_AT))
        return "its partition table cannot be read";
    if (slot_crc32(into + TABLE_AT, (size_t)out->gpt.count * out->gpt.entry_size) !=
        out->gpt.table_crc)
        return "a copy of its partition table is damaged";
    out->header = into + HEADER_AT;
    out->table = into + TABLE_AT;
    return nullptr;
}

// A header's fields that both copies must share: all but its own CRC, where it
// is, where the other is and where its array is.
static bool same_header(const uint8_t *a, const uint8_t *b)
{
    // first and last usable, and the disk's GUID; count, entry size and the
    // array's CRC.
    return !memcmp(a + 40, b + 40, 32) && !memcmp(a + 80, b + 80, 12);
}

static bool read_both(nvme_read_fn *read, void *ctx, uint32_t bs, uint64_t blocks, uint8_t *work,
                      struct copy out[2], const char **why)
{
    *why = read_copy(read, ctx, bs, blocks, 1, blocks - 1, work, &out[0]);
    if (!*why)
        *why = read_copy(read, ctx, bs, blocks, blocks - 1, 1, work + COPY_BYTES, &out[1]);
    if (*why)
        return false;
    if (!same_header(out[0].header, out[1].header) ||
        memcmp(out[0].table, out[1].table, (size_t)out[0].gpt.count * out[0].gpt.entry_size)) {
        *why = "the two copies of its partition table differ";
        return false;
    }
    return true;
}

static bool protective(const uint8_t *mbr)
{
    if (mbr[510] != 0x55 || mbr[511] != 0xaa)
        return false;
    for (unsigned i = 0; i < 4; i++)
        if (mbr[446 + 16 * i + 4] == 0xee)
            return true;
    return false;
}

static bool used(const uint8_t *entry)
{
    static const uint8_t unused[16] = {};
    return memcmp(entry, unused, 16) != 0;
}

const char *nvme_gate_choose(struct nvme_gate *g, nvme_read_fn *read, void *ctx,
                             uint32_t block_size, uint64_t blocks, const uint8_t boot[16],
                             uint8_t work[NVME_GATE_WORK])
{
    static const uint8_t zero[16] = {};
    static const uint8_t esp_type[16] = {0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
                                         0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b};
    static const uint8_t record_type[16] = SLOT_PART_TYPE;
    g->ranges = 0;
    g->boot = false;
    if (!memcmp(boot, zero, 16))
        return "no boot partition is known";
    if (block_size < 512 || block_size > 4096 || (block_size & (block_size - 1)) || blocks < 68)
        return "its size is not one this driver knows";
    uint8_t *again = work + NVME_GATE_WORK / 2;
    if (!read(ctx, 0, 1, work))
        return "its first block cannot be read";
    if (!protective(work))
        return "no protective MBR";
    struct copy first[2], second[2];
    const char *why;
    if (!read_both(read, ctx, block_size, blocks, work, first, &why) ||
        !read_both(read, ctx, block_size, blocks, again, second, &why))
        return why;
    for (unsigned i = 0; i < 2; i++) {
        if (memcmp(first[i].header, second[i].header, 92) ||
            memcmp(first[i].table, second[i].table, SLOT_GPT_TABLE_MAX))
            return "its partition table changed as it was read";
    }

    const struct slot_gpt *gpt = &first[0].gpt;
    const uint8_t *table = first[0].table, *found = nullptr;
    unsigned boots = 0, records = 0;
    for (uint32_t i = 0; i < gpt->count; i++) {
        const uint8_t *e = table + (size_t)i * gpt->entry_size;
        if (!used(e))
            continue;
        uint64_t from = get64(e + 32), to = get64(e + 40);
        if (from > to || from < gpt->first_usable || to > gpt->last_usable)
            return "a partition of its table lies outside the usable blocks";
        for (uint32_t k = i + 1; k < gpt->count; k++) {
            const uint8_t *o = table + (size_t)k * gpt->entry_size;
            if (used(o) && from <= get64(o + 40) && get64(o + 32) <= to)
                return "two partitions of its table overlap";
        }
        if (!memcmp(e + 16, boot, 16)) {
            boots++;
            found = e;
        }
        records += !memcmp(e, record_type, 16);
    }
    if (!boots)
        return "no boot partition here";
    if (boots > 1)
        return "two of its partitions have the boot partition's GUID";
    if (memcmp(found, esp_type, 16))
        return "the boot partition is not an EFI System Partition";
    g->boot = true;
    g->boot_range = (struct nvme_range){get64(found + 32), get64(found + 40)};

    uint64_t copy[2];
    if (records != 1 ||
        slot_gpt_find(gpt, table, block_size, g->boot_range.first, copy) != SLOT_GPT_FOUND)
        return records > 1 ? "it has two slot record partitions" : "no slot record partition";
    g->range[0] = g->boot_range;
    g->range[1] = (struct nvme_range){copy[0], copy[0]};
    g->range[2] = (struct nvme_range){copy[1], copy[1]};
    g->ranges = NVME_RANGES;
    return nullptr;
}
