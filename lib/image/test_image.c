// SPDX-License-Identifier: BSD-2-Clause
// Reads the image back with a reader of its own.
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <rt/test.h>
#include <image/image.h>

static uint32_t get16(const uint8_t *p)
{
    return (uint32_t)(p[0] | p[1] << 8);
}

static uint32_t get32(const uint8_t *p)
{
    return get16(p) | get16(p + 2) << 16;
}

static uint32_t crc32(const uint8_t *p, size_t n)
{
    uint32_t c = 0xffffffff;
    for (size_t i = 0; i < n; i++) {
        c ^= p[i];
        for (int k = 0; k < 8; k++)
            c = c & 1 ? c >> 1 ^ 0xedb88320 : c >> 1;
    }
    return ~c;
}

struct volume {
    const uint8_t *fat, *data;
};

static size_t read_chain(struct volume v, uint32_t cluster, uint8_t *out, size_t max)
{
    size_t n = 0;
    while (cluster >= 2 && cluster < 0x0ffffff8 && n + 512 <= max) {
        memcpy(out + n, v.data + (size_t)(cluster - 2) * 512, 512);
        n += 512;
        cluster = get32(v.fat + 4 * cluster);
    }
    return n;
}

// Finds name (long or short form, any case) in a directory.
static bool find(struct volume v, uint32_t dir, const char *name, uint32_t *cluster, uint32_t *size)
{
    static uint8_t entries[64 * 512];
    size_t n = read_chain(v, dir, entries, sizeof entries);
    char longer[256] = {0};
    for (size_t at = 0; at < n && entries[at]; at += 32) {
        const uint8_t *e = entries + at;
        if (e[11] == 0x0f) {
            static const int offs[13] = {1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30};
            for (int i = 0; i < 13; i++) {
                uint32_t c = get16(e + offs[i]);
                longer[((e[0] & 0x1f) - 1) * 13 + i] = c == 0xffff ? 0 : (char)c;
            }
            continue;
        }
        char shorter[13];
        int o = 0;
        for (int i = 0; i < 8 && e[i] != ' '; i++)
            shorter[o++] = (char)e[i];
        if (e[8] != ' ')
            shorter[o++] = '.';
        for (int i = 8; i < 11 && e[i] != ' '; i++)
            shorter[o++] = (char)e[i];
        shorter[o] = 0;
        const char *have = longer[0] ? longer : shorter;
        if (!strcasecmp(have, name)) {
            *cluster = get16(e + 20) << 16 | get16(e + 26);
            *size = get32(e + 28);
            return true;
        }
        memset(longer, 0, sizeof longer);
    }
    return false;
}

static bool holds(struct volume v, const struct image_file *f)
{
    char path[256];
    snprintf(path, sizeof path, "%s", f->path);
    uint32_t cluster = 2, size = 0;
    for (char *part = strtok(path, "/"); part; part = strtok(nullptr, "/")) {
        if (!find(v, cluster, part, &cluster, &size))
            return false;
    }
    if (size != f->size)
        return false;
    uint8_t *got = malloc(size + 512);
    read_chain(v, cluster, got, size + 512);
    bool same = !memcmp(got, f->data, size);
    free(got);
    return same;
}

int main(void)
{
    uint8_t *image = malloc(IMAGE_SIZE);
    uint8_t *again = malloc(IMAGE_SIZE);
    static uint8_t big[100000];
    for (size_t i = 0; i < sizeof big; i++)
        big[i] = (uint8_t)(i * 7);
    // path, data, size
#define FILE_OF(p, d, n)                                                                           \
    {                                                                                              \
        .path = (p), .data = (d), .size = (n)                                                      \
    }
    const struct image_file files[] = {
        FILE_OF("EFI/BOOT/BOOTAA64.EFI", big, sizeof big),
        FILE_OF("vectra/proof.elf", big, 513),
        FILE_OF("vectra/a/a-long-name.one.text", big, 3),
        FILE_OF("vectra/a/a-long-name.two.text", big + 1, 4),
        FILE_OF("vectra/empty", big, 0),
    };
    static uint8_t record[2][512] = {{"first"}, {"second"}};
    const uint8_t *const records[2] = {record[0], record[1]};
    CHECK(!image_write(image, files, 5, records));
    CHECK(!image_write(again, files, 5, records));
    CHECK(!memcmp(image, again, IMAGE_SIZE));

    CHECK(image[510] == 0x55 && image[511] == 0xaa && image[450] == 0xee);
    for (int copy = 0; copy < 2; copy++) {
        const uint8_t *h = image + (copy ? IMAGE_SIZE - 512 : 512);
        uint8_t header[92];
        memcpy(header, h, 92);
        memset(header + 16, 0, 4);
        CHECK(!memcmp(h, "EFI PART", 8) && crc32(header, 92) == get32(h + 16));
        CHECK(crc32(image + (size_t)get32(h + 72) * 512, 128 * 128) == get32(h + 88));
    }

    // The second entry is the record's partition, after the first one's end; its
    // copies are at its start and its middle.
    const uint8_t *entries = image + (size_t)get32(image + 512 + 72) * 512;
    uint32_t at = get32(entries + 128 + 32);
    CHECK(at == get32(entries + 40) + 1 && get32(entries + 128 + 40) == at + 2047);
    CHECK(!memcmp(image + (size_t)at * 512, record[0], 512));
    CHECK(!memcmp(image + (size_t)(at + 1024) * 512, record[1], 512));

    const uint8_t *part = image + 2048 * 512;
    uint32_t reserved = get16(part + 14), fat_sectors = get32(part + 36);
    struct volume v = {part + reserved * 512, part + (reserved + 2 * fat_sectors) * 512};
    for (int i = 0; i < 5; i++)
        CHECK(holds(v, &files[i]));

    // A capacity: the file is that long, zeros past its data. Files marked
    // together share a block, whatever else their directory holds.
    static uint8_t padded[8192];
    memcpy(padded, big, 600);
    static char filler[20][16];
    struct image_file sized[23];
    for (int i = 0; i < 20; i++) {
        snprintf(filler[i], sizeof filler[i], "d/long-name-%d", i);
        sized[i] = (struct image_file){.path = filler[i], .data = big, .size = 1};
    }
    sized[20] = (struct image_file){"d/ONE", big, 600, sizeof padded, true};
    sized[21] = (struct image_file){"d/TWO", nullptr, 0, sizeof padded, true};
    sized[22] = (struct image_file){"d/THREE", nullptr, 0, sizeof padded, true};
    CHECK(!image_write(again, sized, 23, records));
    part = again + 2048 * 512;
    v = (struct volume){part + reserved * 512, part + (reserved + 2 * fat_sectors) * 512};
    CHECK(holds(v, &(struct image_file)FILE_OF("d/ONE", padded, sizeof padded)));
    static const uint8_t zeros[8192];
    CHECK(holds(v, &(struct image_file)FILE_OF("d/TWO", zeros, sizeof zeros)));
    uint32_t cluster, size;
    CHECK(find(v, 2, "d", &cluster, &size));
    const uint8_t *dir = v.data + (size_t)(cluster - 2) * 512;
    CHECK(!memcmp(dir + 2 * 32, "ONE        ", 11) && !memcmp(dir + 3 * 32, "TWO        ", 11) &&
          !memcmp(dir + 4 * 32, "THREE      ", 11));

    // A name that is 8.3 already, after a long one whose number it would be.
    const struct image_file alike[] = {FILE_OF("d/abcdefghij.txt", big, 5),
                                       FILE_OF("d/ABCDEF~1.TXT", big + 1, 6)};
    CHECK(!image_write(again, alike, 2, records));
    v = (struct volume){part + reserved * 512, part + (reserved + 2 * fat_sectors) * 512};
    CHECK(holds(v, &alike[0]) && holds(v, &alike[1]));
    CHECK(find(v, 2, "d", &cluster, &size));
    dir = v.data + (size_t)(cluster - 2) * 512;
    // ".", "..", two long entries, then the two 8.3 names.
    CHECK(!memcmp(dir + 5 * 32, "ABCDEF~1TXT", 11) && memcmp(dir + 4 * 32, dir + 5 * 32, 11));

    memset(again, 0x5a, IMAGE_SIZE);
    const struct image_file over[] = {{.path = "c", .data = big, .size = 2, .capacity = 1}};
    const struct image_file apart[] = {{.path = "x/y", .data = big, .size = 1, .together = true},
                                       {.path = "z/y", .data = big, .size = 1, .together = true}};
    CHECK(image_write(again, over, 1, records));
    CHECK(image_write(again, apart, 2, records));
    const struct image_file bad[] = {FILE_OF("a?b", big, 1)};
    const struct image_file twice[] = {FILE_OF("x/y", big, 1), FILE_OF("X/Y", big, 1)};
    const struct image_file through[] = {FILE_OF("x", big, 1), FILE_OF("x/y", big, 1)};
    const struct image_file huge[] = {FILE_OF("h", big, IMAGE_SIZE)};
    CHECK(image_write(again, bad, 1, records));
    CHECK(image_write(again, twice, 2, records));
    CHECK(image_write(again, through, 2, records));
    CHECK(image_write(again, huge, 1, records));
    CHECK(again[0] == 0x5a && again[IMAGE_SIZE - 1] == 0x5a); // nothing written
    free(image);
    free(again);
    return TEST_RESULT();
}
