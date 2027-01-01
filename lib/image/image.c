// SPDX-License-Identifier: BSD-2-Clause
#include <stdlib.h>
#include <string.h>
#include <image/image.h>
#include <slot/slot.h>

enum {
    SECTOR = 512,
    SECTORS = IMAGE_SIZE / SECTOR,
    PART_START = 2048,
    RECORD_SECTORS = SLOT_PART_BYTES / SECTOR,
    PART_SECTORS = SECTORS - PART_START - RECORD_SECTORS - 2048,
    RECORD_START = PART_START + PART_SECTORS,
    RESERVED = 32,
    FATS = 2,
    // Enough 4-byte entries for every sector of the partition.
    FAT_SECTORS = (PART_SECTORS + 2 + 127) / 128,
    DATA_START = RESERVED + FATS * FAT_SECTORS,
    CLUSTERS = PART_SECTORS - DATA_START, // one sector each
    END_OF_CHAIN = 0x0fffffff,
    ENTRY = 32,
    NAME_MAX_CHARS = 64,
    NODES = 512,
    DATE = 0x5d21, // 2026-09-01, fixed
};

static_assert(CLUSTERS >= 65525, "too small for FAT32");

struct node {
    char name[NAME_MAX_CHARS];
    char short_name[11];
    bool directory;
    bool long_entry;
    int parent;
    bool together;
    const uint8_t *data;
    size_t size;     // of the data
    size_t capacity; // of the file
    uint32_t cluster;
    uint32_t clusters;
};

static void put16(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static void put32(uint8_t *p, uint32_t v)
{
    put16(p, v);
    put16(p + 2, v >> 16);
}

static void put64(uint8_t *p, uint64_t v)
{
    put32(p, (uint32_t)v);
    put32(p + 4, (uint32_t)(v >> 32));
}

static uint32_t crc32(const uint8_t *p, size_t n)
{
    uint32_t c = 0xffffffff;
    for (size_t i = 0; i < n; i++) {
        c ^= p[i];
        for (int k = 0; k < 8; k++)
            c = c >> 1 ^ (0xedb88320 & (0 - (c & 1)));
    }
    return ~c;
}

static int upper(int c)
{
    return c >= 'a' && c <= 'z' ? c - 32 : c;
}

static bool same_name(const char *a, const char *b)
{
    while (*a && upper(*a) == upper(*b))
        a++, b++;
    return *a == *b;
}

static bool short_char(int c)
{
    return (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || (c && strchr("_-~!#$%&'()@^{}", c));
}

// Sets the 8.3 name before any number; a long entry is needed unless the name
// is already one.
static void make_basis(struct node *n)
{
    memset(n->short_name, ' ', 11);
    const char *dot = strrchr(n->name, '.');
    size_t base = dot ? (size_t)(dot - n->name) : strlen(n->name);
    size_t ext = dot ? strlen(dot + 1) : 0;
    bool exact = base >= 1 && base <= 8 && ext <= 3 && (!dot || ext);
    for (size_t i = 0; exact && i < strlen(n->name); i++)
        exact = (n->name + i == dot) || short_char(n->name[i]);
    n->long_entry = !exact;

    size_t o = 0;
    for (size_t i = 0; i < base && o < (exact ? 8u : 6u); i++) {
        if (short_char(upper(n->name[i])))
            n->short_name[o++] = (char)upper(n->name[i]);
    }
    for (size_t i = 0, e = 8; dot && i < ext && e < 11; i++) {
        if (short_char(upper(dot[1 + i])))
            n->short_name[e++] = (char)upper(dot[1 + i]);
    }
}

// A long name's 8.3 name gets ~N, unique among the siblings' final ones: those
// that are 8.3 already, wherever they stand, and those numbered before it.
static void number_short(struct node *nodes, int count, struct node *n)
{
    size_t o = 0;
    while (o < 6 && n->short_name[o] != ' ')
        o++;

    // Append ~N, unique among the siblings made so far.
    for (int number = 1;; number++) {
        char tail[8];
        int length = 0;
        for (int v = number; v; v /= 10)
            tail[length++] = (char)('0' + v % 10);
        size_t at = o < (size_t)(7 - length) ? o : (size_t)(7 - length);
        n->short_name[at] = '~';
        for (int i = 0; i < length; i++)
            n->short_name[at + 1 + (size_t)i] = tail[length - 1 - i];
        bool taken = false;
        for (int i = 0; i < count; i++) {
            if (&nodes[i] != n && nodes[i].parent == n->parent &&
                (&nodes[i] < n || !nodes[i].long_entry) &&
                !memcmp(nodes[i].short_name, n->short_name, 11))
                taken = true;
        }
        if (!taken)
            return;
    }
}

static bool name_ok(const char *s, size_t n)
{
    if (!n || n >= NAME_MAX_CHARS || s[n - 1] == '.' || s[n - 1] == ' ' || s[0] == ' ')
        return false;
    for (size_t i = 0; i < n; i++) {
        if ((unsigned char)s[i] < 32 || (unsigned char)s[i] > 126 || strchr("\"*/:<>?\\|", s[i]))
            return false;
    }
    return !(n == 1 && s[0] == '.') && !(n == 2 && s[0] == '.' && s[1] == '.');
}

// Builds the tree. Node 0 is the root.
static const char *plan(struct node *nodes, int *count, const struct image_file *files, size_t n)
{
    nodes[0] = (struct node){.directory = true, .parent = -1};
    *count = 1;
    for (size_t f = 0; f < n; f++) {
        const char *at = files[f].path;
        int parent = 0;
        for (;;) {
            const char *slash = strchr(at, '/');
            size_t length = slash ? (size_t)(slash - at) : strlen(at);
            if (!name_ok(at, length))
                return "a name FAT cannot hold";
            char name[NAME_MAX_CHARS] = {0};
            memcpy(name, at, length);
            int found = -1;
            for (int i = 1; i < *count; i++) {
                if (nodes[i].parent == parent && same_name(nodes[i].name, name))
                    found = i;
            }
            if (found >= 0) {
                if (!slash || !nodes[found].directory)
                    return "one path twice";
            } else {
                if (*count == NODES)
                    return "too many names";
                found = (*count)++;
                nodes[found] = (struct node){.directory = slash != nullptr, .parent = parent};
                memcpy(nodes[found].name, name, NAME_MAX_CHARS);
                if (!slash) {
                    nodes[found].data = files[f].data;
                    nodes[found].size = files[f].size;
                    nodes[found].capacity = files[f].capacity ? files[f].capacity : files[f].size;
                    nodes[found].together = files[f].together;
                }
            }
            if (!slash)
                break;
            parent = found;
            at = slash + 1;
        }
    }
    return nullptr;
}

static uint32_t entries_of(const struct node *n)
{
    return 1 + (n->long_entry ? (uint32_t)(strlen(n->name) + 12) / 13 : 0);
}

// The files marked together are written first in their directory, after "." and
// "..": here that they are in one, and that their entries end within its first
// block.
static bool together_fits(const struct node *nodes, int count)
{
    int parent = -1;
    uint32_t entries = 0;
    for (int i = 1; i < count; i++) {
        if (!nodes[i].together)
            continue;
        if (parent >= 0 && nodes[i].parent != parent)
            return false;
        parent = nodes[i].parent;
        entries += entries_of(&nodes[i]);
    }
    return (entries + (parent > 0 ? 2 : 0)) * ENTRY <= SECTOR;
}

static uint8_t *cluster_at(uint8_t *image, uint32_t cluster)
{
    return image + (size_t)(PART_START + DATA_START + cluster - 2) * SECTOR;
}

static void short_entry(uint8_t *e, const char name[11], bool directory, uint32_t cluster,
                        uint32_t size)
{
    memcpy(e, name, 11);
    e[11] = directory ? 0x10 : 0x20;
    put16(e + 16, DATE);
    put16(e + 18, DATE);
    put16(e + 20, cluster >> 16);
    put16(e + 24, DATE);
    put16(e + 26, cluster & 0xffff);
    put32(e + 28, size);
}

static uint8_t *write_entry(uint8_t *e, const struct node *n)
{
    if (n->long_entry) {
        uint8_t sum = 0;
        for (int i = 0; i < 11; i++)
            sum = (uint8_t)((sum >> 1 | sum << 7) + (uint8_t)n->short_name[i]);
        size_t length = strlen(n->name);
        uint32_t parts = (uint32_t)(length + 12) / 13;
        for (uint32_t p = parts; p; p--, e += ENTRY) {
            e[0] = (uint8_t)(p | (p == parts ? 0x40 : 0));
            e[11] = 0x0f;
            e[13] = sum;
            for (int i = 0; i < 13; i++) {
                static const uint8_t at[13] = {1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30};
                size_t k = (p - 1) * 13 + (size_t)i;
                uint16_t c = k < length ? (uint8_t)n->name[k] : k == length ? 0 : 0xffff;
                put16(e + at[i], c);
            }
        }
    }
    short_entry(e, n->short_name, n->directory, n->cluster,
                n->directory ? 0 : (uint32_t)n->capacity);
    return e + ENTRY;
}

static void write_fat32(uint8_t *image, const struct node *nodes, int count)
{
    uint8_t *part = image + (size_t)PART_START * SECTOR;
    uint8_t *b = part;
    memcpy(b, "\xeb\x58\x90VECTRA  ", 11);
    put16(b + 11, SECTOR);
    b[13] = 1;
    put16(b + 14, RESERVED);
    b[16] = FATS;
    b[21] = 0xf8;
    put16(b + 24, 63);
    put16(b + 26, 255);
    put32(b + 28, PART_START);
    put32(b + 32, PART_SECTORS);
    put32(b + 36, FAT_SECTORS);
    put32(b + 44, 2); // root cluster
    put16(b + 48, 1); // FSInfo
    put16(b + 50, 6); // backup boot sector
    b[64] = 0x80;
    b[66] = 0x29;
    put32(b + 67, 0x56584f53); // volume serial
    memcpy(b + 71, "VECTRA ESP FAT32   ", 19);
    put16(b + 510, 0xaa55);

    uint8_t *info = part + SECTOR;
    put32(info, 0x41615252);
    put32(info + 484, 0x61417272);
    put32(info + 488, 0xffffffff); // free count unknown
    put32(info + 492, 0xffffffff);
    put16(info + 510, 0xaa55);
    memcpy(part + 6 * SECTOR, part, 2 * SECTOR);

    for (int f = 0; f < FATS; f++) {
        uint8_t *fat = part + (size_t)(RESERVED + f * FAT_SECTORS) * SECTOR;
        put32(fat, 0x0ffffff8);
        put32(fat + 4, END_OF_CHAIN);
        for (int i = 0; i < count; i++) {
            for (uint32_t c = 0; c < nodes[i].clusters; c++) {
                uint32_t cluster = nodes[i].cluster + c;
                put32(fat + 4 * cluster, c + 1 == nodes[i].clusters ? END_OF_CHAIN : cluster + 1);
            }
        }
    }

    for (int i = 0; i < count; i++) {
        const struct node *n = &nodes[i];
        if (!n->directory) {
            if (n->size)
                memcpy(cluster_at(image, n->cluster), n->data, n->size);
            continue;
        }
        uint8_t *e = cluster_at(image, n->cluster);
        if (i) {
            // ".." names cluster 0 when the parent is the root.
            uint32_t up = n->parent ? nodes[n->parent].cluster : 0;
            short_entry(e, ".          ", true, n->cluster, 0);
            short_entry(e + ENTRY, "..         ", true, up, 0);
            e += 2 * ENTRY;
        }
        for (int pass = 0; pass < 2; pass++) {
            for (int c = 1; c < count; c++) {
                if (nodes[c].parent == i && nodes[c].together == !pass)
                    e = write_entry(e, &nodes[c]);
            }
        }
    }
}

static void write_gpt(uint8_t *image)
{
    // Protective MBR.
    uint8_t *p = image + 446;
    p[1] = 0;
    p[2] = 2;
    p[4] = 0xee;
    p[5] = p[6] = p[7] = 0xff;
    put32(p + 8, 1);
    put32(p + 12, SECTORS - 1);
    put16(image + 510, 0xaa55);

    static const uint8_t esp_type[16] = {0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
                                         0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b};
    uint8_t entries[128 * 128] = {0};
    memcpy(entries, esp_type, 16);
    memcpy(entries + 16, "VectraOS ESP 001", 16);
    put64(entries + 32, PART_START);
    put64(entries + 40, PART_START + PART_SECTORS - 1);
    for (const char *s = "ESP", *at = s; *at; at++)
        put16(entries + 56 + 2 * (at - s), (uint8_t)*at);

    static const uint8_t record_type[16] = SLOT_PART_TYPE;
    uint8_t *record = entries + 128;
    memcpy(record, record_type, 16);
    memcpy(record + 16, "VectraOS REC 001", 16);
    put64(record + 32, RECORD_START);
    put64(record + 40, RECORD_START + RECORD_SECTORS - 1);
    for (const char *s = "record", *at = s; *at; at++)
        put16(record + 56 + 2 * (at - s), (uint8_t)*at);

    for (int copy = 0; copy < 2; copy++) {
        uint64_t self = copy ? SECTORS - 1 : 1;
        uint64_t table = copy ? SECTORS - 33 : 2;
        uint8_t *h = image + self * SECTOR;
        memcpy(h, "EFI PART", 8);
        put32(h + 8, 0x10000);
        put32(h + 12, 92);
        put64(h + 24, self);
        put64(h + 32, copy ? 1 : SECTORS - 1);
        put64(h + 40, 34);
        put64(h + 48, SECTORS - 34);
        memcpy(h + 56, "VectraOS disk 01", 16);
        put64(h + 72, table);
        put32(h + 80, 128);
        put32(h + 84, 128);
        put32(h + 88, crc32(entries, sizeof entries));
        put32(h + 16, crc32(h, 92));
        memcpy(image + table * SECTOR, entries, sizeof entries);
    }
}

const char *image_write(uint8_t *image, const struct image_file *files, size_t n,
                        const uint8_t *const record[2])
{
    if (n > IMAGE_FILES)
        return "too many files";
    for (size_t f = 0; f < n; f++) {
        if (files[f].size >= IMAGE_SIZE || files[f].capacity >= IMAGE_SIZE)
            return "does not fit";
        if (files[f].capacity && files[f].capacity < files[f].size)
            return "a file over its capacity";
    }
    static struct node nodes[NODES];
    int count;
    const char *error = plan(nodes, &count, files, n);
    if (error)
        return error;
    for (int i = 1; i < count; i++)
        make_basis(&nodes[i]);
    for (int i = 1; i < count; i++) {
        if (nodes[i].long_entry)
            number_short(nodes, count, &nodes[i]);
    }
    if (!together_fits(nodes, count))
        return "entries that cannot share a block";

    uint32_t next = 2;
    for (int i = 0; i < count; i++) {
        size_t bytes = nodes[i].capacity;
        if (nodes[i].directory) {
            uint32_t entries = i ? 2 : 0;
            for (int c = 1; c < count; c++) {
                if (nodes[c].parent == i)
                    entries += entries_of(&nodes[c]);
            }
            bytes = entries ? (size_t)entries * ENTRY : SECTOR;
        }
        nodes[i].clusters = (uint32_t)((bytes + SECTOR - 1) / SECTOR);
        nodes[i].cluster = nodes[i].clusters ? next : 0;
        if (nodes[i].clusters > CLUSTERS - (next - 2))
            return "does not fit";
        next += nodes[i].clusters;
    }

    memset(image, 0, IMAGE_SIZE);
    write_gpt(image);
    write_fat32(image, nodes, count);
    for (int i = 0; i < 2; i++) {
        if (record[i])
            memcpy(image + (RECORD_START + (size_t)i * RECORD_SECTORS / 2) * SECTOR, record[i],
                   SECTOR);
    }
    return nullptr;
}
