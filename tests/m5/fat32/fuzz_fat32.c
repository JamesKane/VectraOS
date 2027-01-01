// SPDX-License-Identifier: BSD-2-Clause
// libFuzzer over the FAT32 map: the input is a list of changes to one volume's
// boot sector, FATs, directories and first data (tools/fuzz-fat32.sh).
#include "volume.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    static struct volume v;
    static struct fat32_map map;
    static uint64_t region[3];
    if (!v.image) {
        volume_make(&v);
        region[0] = PART_FIRST;                                           // the boot sector
        region[1] = PART_FIRST + v.reserved;                              // the first FAT
        region[2] = PART_FIRST + v.reserved + 2 * (uint64_t)v.fat_blocks; // the data
    }
    // Four bytes a change: region and FAT copy, a 16-bit place, the new value.
    v.patches = 0;
    for (; size >= 4 && v.patches < PATCHES; data += 4, size -= 4) {
        unsigned which = data[0] % 3u;
        uint64_t at = (uint64_t)data[1] | (uint64_t)data[2] << 8;
        uint64_t base = region[which] * BLOCK;
        if (which == 0)
            at %= BLOCK;
        if (which == 1) {
            at %= 8192;
            if (data[0] & 0x80)
                base += (uint64_t)v.fat_blocks * BLOCK; // the second
        }
        if (which == 2 && data[0] & 0x80)
            at %= 4 * BLOCK; // mostly the root and the first directories
        v.patch[v.patches].at = base + at;
        v.patch[v.patches++].value = data[3];
    }
    if (volume_map(&v, &map) == FAT32_OK && !map_sound(&v, &map))
        abort();
    return 0;
}
