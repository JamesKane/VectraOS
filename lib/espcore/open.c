// SPDX-License-Identifier: BSD-2-Clause
// Finding the disk and reading what is on it (M05-3 §2, §4.3). Every field of
// the GPT and the volume is untrusted.
#include <stdckdint.h>
#include "internal.h"

static uint64_t get64(const uint8_t *p)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--)
        v = v << 8 | p[i];
    return v;
}

// The partition with this unique GUID in the table of the header at `at`.
static enum slot_gpt_result search(const struct esp_disk *d, uint64_t at,
                                   const uint8_t partition[16], uint8_t *buffer,
                                   struct esp_place *out)
{
    static const uint8_t unused[16] = {};
    struct slot_gpt gpt;
    uint32_t bs = d->block_size;
    if (!d->read(d->ctx, at, 1, buffer) || !slot_gpt_header(buffer, bs, at, d->blocks - 1, &gpt))
        return SLOT_GPT_DAMAGED;
    uint32_t blocks = slot_gpt_blocks(&gpt, bs);
    if ((uint64_t)blocks * bs > ESP_PROBE_BYTES || !d->read(d->ctx, gpt.table, blocks, buffer) ||
        slot_crc32(buffer, (size_t)gpt.count * gpt.entry_size) != gpt.table_crc)
        return SLOT_GPT_DAMAGED;
    for (uint32_t i = 0; i < gpt.count; i++) {
        const uint8_t *entry = buffer + (size_t)i * gpt.entry_size;
        // Unused entries are not compared.
        if (!memcmp(entry, unused, 16) || memcmp(entry + 16, partition, 16) != 0)
            continue;
        uint64_t first = get64(entry + 32), last = get64(entry + 40);
        if (first < gpt.first_usable || last > gpt.last_usable || last < first)
            return SLOT_GPT_NONE;
        *out = (struct esp_place){.first = first, .blocks = last - first + 1};
        uint64_t copy[2];
        if (slot_gpt_find(&gpt, buffer, bs, first, copy) == SLOT_GPT_FOUND &&
            // A record inside the ESP would be a file's data.
            (copy[1] < first || copy[0] > last)) {
            out->record = true;
            out->copy[0] = copy[0];
            out->copy[1] = copy[1];
        }
        return SLOT_GPT_FOUND;
    }
    return SLOT_GPT_NONE;
}

bool esp_probe(const struct esp_disk *d, const uint8_t partition[16], uint8_t *buffer,
               struct esp_place *out)
{
    static const uint8_t zero[16] = {};
    *out = (struct esp_place){};
    // A GUID of all zeros matches nothing.
    if (!memcmp(partition, zero, 16) || d->block_size < SLOT_SECTOR ||
        d->block_size > FAT32_BLOCK_MAX || (d->block_size & (d->block_size - 1)) || d->blocks < 3)
        return false;
    enum slot_gpt_result found = search(d, 1, partition, buffer, out);
    if (found == SLOT_GPT_DAMAGED)
        found = search(d, d->blocks - 1, partition, buffer, out);
    return found == SLOT_GPT_FOUND;
}

static const char *const pair_names[ESP_PAIRS] = {
    "node/key", "node/trust", "node/net", "store/grants", "store/lock", "store/installs",
};

const char *esp_pair_name(unsigned pair)
{
    return pair < ESP_PAIRS ? pair_names[pair] : nullptr;
}

static const struct fat32_want *wanted(bool arm64)
{
    static struct fat32_want want[ESP_FILES];
    static const char *const fixed[ESP_PAIR_FILES] = {
        "vectra/a/boot.efi",      "vectra/a/kernel.elf",    "vectra/a/bootfs.img",
        "vectra/a/cmdline",       "vectra/a/manifest",      "vectra/b/boot.efi",
        "vectra/b/kernel.elf",    "vectra/b/bootfs.img",    "vectra/b/cmdline",
        "vectra/b/manifest",      "EFI/vectra/BOOTX64.EFI", "EFI/vectra/LOADER.OLD",
        "EFI/vectra/LOADER.NEW",
    };
    static const char *const pairs[2 * ESP_PAIRS] = {
        "vectra/node/key.0",      "vectra/node/key.1",      "vectra/node/trust.0",
        "vectra/node/trust.1",    "vectra/node/net.0",      "vectra/node/net.1",
        "vectra/store/grants.0",  "vectra/store/grants.1",  "vectra/store/lock.0",
        "vectra/store/lock.1",    "vectra/store/installs.0", "vectra/store/installs.1",
    };
    for (unsigned i = 0; i < ESP_PAIR_FILES; i++)
        want[i].path = fixed[i];
    if (arm64)
        want[ESP_LOADER].path = "EFI/vectra/BOOTAA64.EFI";
    for (unsigned i = 0; i < 2 * ESP_PAIRS; i++)
        want[ESP_PAIR_FILES + i].path = pairs[i];
    return want;
}

bool esp_build_map(struct esp *e)
{
    const struct fat32_disk disk = {.read = e->disk.read,
                                    .ctx = e->disk.ctx,
                                    .block_size = e->disk.block_size,
                                    .part_first = e->place.first,
                                    .part_blocks = e->place.blocks};
    enum fat32_error err =
        fat32_map_build(&disk, wanted(e->boot.arm64), ESP_FILES, &e->scratch, &e->map);
    if (err != FAT32_OK && !e->read_only)
        e->read_only = fat32_error_text(err);
    return err == FAT32_OK;
}

void esp_read_pairs(struct esp *e)
{
    uint32_t bs = e->disk.block_size;
    for (unsigned p = 0; p < ESP_PAIRS; p++) {
        struct esp_pair *pair = &e->pair[p];
        *pair = (struct esp_pair){};
        unsigned first = ESP_PAIR_FILES + 2 * p;
        const struct fat32_file *a = &e->map.file[first], *b = &e->map.file[first + 1];
        if (!a->present || !b->present || a->capacity != b->capacity ||
            a->capacity < SLOT_ENVELOPE_HEADER || a->capacity > ESP_PAIR_MAX)
            continue;
        uint32_t blocks = fat32_blocks(a, bs);
        if ((uint64_t)blocks * bs > ESP_PAIR_MAX || !esp_get(e, first, 0, blocks, e->copy[0]) ||
            !esp_get(e, first + 1, 0, blocks, e->copy[1]))
            continue;
        struct slot_envelope_pair picked;
        slot_envelope_pick(e->copy[0], a->capacity, e->copy[1], b->capacity, &picked);
        *pair = (struct esp_pair){.usable = true,
                                  .empty = picked.empty,
                                  .target = picked.target,
                                  .next_seq = picked.next_seq};
    }
}

void esp_open(struct esp *e, const struct esp_disk *disk, const struct esp_boot *boot,
              const struct esp_place *place)
{
    memset(e, 0, sizeof *e);
    e->disk = *disk;
    e->boot = *boot;
    e->place = *place;
    if (boot->slot != SLOT_A && boot->slot != SLOT_B)
        e->read_only = "the running slot is not known";

    if (!esp_build_map(e))
        return;
    esp_read_pairs(e);

    uint64_t end;
    if (!place->record || ckd_add(&end, place->copy[1], 1u) || end > disk->blocks) {
        e->read_only = "no record partition";
        return;
    }
    size_t n[2];
    for (int i = 0; i < 2; i++)
        n[i] = disk->read(disk->ctx, place->copy[i], 1, e->copy[i]) ? SLOT_SECTOR : 0;
    e->have_record = slot_record_read(e->copy[0], n[0], e->copy[1], n[1], &e->record, &e->older);
    if (!e->have_record)
        e->read_only = "the slot record does not decode";
}

bool esp_proved(const struct esp *e)
{
    if (!e->boot.trial)
        return true;
    // Committed, or committed and since then another slot staged.
    const struct slot_record *r = &e->record;
    return e->have_record && r->good == e->boot.slot &&
           (r->state == SLOT_COMMITTED || (r->state == SLOT_TRIAL && r->active != e->boot.slot));
}

bool esp_confirmed(const struct esp *e)
{
    return !e->boot.warm_boots && esp_proved(e);
}
