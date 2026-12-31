// SPDX-License-Identifier: BSD-2-Clause
// Three passes over the volume: find the wanted files, follow their chains, then
// walk every file and directory looking for one that shares a cluster with them.
#include <stdckdint.h>
#include <rt/string.h>
#include <fat32/fat32.h>

#define ENTRY 32
#define ATTR_VOLUME 0x08
#define ATTR_DIRECTORY 0x10
#define ATTR_LONG 0x0F
#define ATTR_LONG_MASK 0x3F
#define FAT_MASK 0x0FFFFFFF
#define FAT_BAD 0x0FFFFFF7
#define FAT_END 0x0FFFFFF8 // and above
#define CLUSTERS_MIN 65525
#define LONG_PARTS 20
#define LONG_CHARS (LONG_PARTS * 13)

struct volume {
    const struct fat32_disk *disk;
    struct fat32_scratch *scratch;
    uint32_t block_size;
    uint32_t cluster_blocks;
    uint32_t clusters; // data clusters, numbered from 2
    uint32_t root;
    uint32_t fats, active, fat_blocks;
    uint64_t fat_first; // block of the first FAT
    uint64_t data_first;
    uint64_t fat_at; // the block in scratch->fat, 0 for none (block 0 holds no FAT)
};

static uint16_t get16(const uint8_t *p)
{
    return (uint16_t)(p[0] | p[1] << 8);
}

static uint32_t get32(const uint8_t *p)
{
    return get16(p) | (uint32_t)get16(p + 2) << 16;
}

static void put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
}

static bool read_blocks(const struct volume *v, uint64_t block, void *out)
{
    return v->disk->read(v->disk->ctx, block, 1, out);
}

static bool power_of_two(uint32_t x)
{
    return x && !(x & (x - 1));
}

static enum fat32_error open_volume(struct volume *v)
{
    const struct fat32_disk *d = v->disk;
    uint32_t bs = d->block_size;
    uint64_t end;
    if (!d->read || !power_of_two(bs) || bs < 512 || bs > FAT32_BLOCK_MAX || !d->part_blocks ||
        ckd_add(&end, d->part_first, d->part_blocks))
        return FAT32_BAD_ARGUMENT;
    uint8_t *b = v->scratch->dir;
    if (!read_blocks(v, d->part_first, b))
        return FAT32_IO;

    uint32_t sector = get16(b + 11), per_cluster = b[13], reserved = get16(b + 14), fats = b[16];
    uint32_t total = get32(b + 32), fat_size = get32(b + 36), flags = get16(b + 40);
    // FAT32 is told from the others by having neither a fixed root nor 16-bit
    // sizes, and by its number of clusters.
    if (b[510] != 0x55 || b[511] != 0xAA || !power_of_two(sector) || !power_of_two(per_cluster) ||
        !reserved || fats < 1 || fats > 2 || get16(b + 17) != 0 || get16(b + 19) != 0 ||
        get16(b + 22) != 0 || !total || !fat_size || get16(b + 42) != 0)
        return FAT32_NOT_FAT32;
    if (sector != bs)
        return FAT32_SECTOR_SIZE;
    if (total > d->part_blocks)
        return FAT32_OUTSIDE;

    uint64_t data = reserved + (uint64_t)fats * fat_size;
    if (data >= total)
        return FAT32_NOT_FAT32;
    uint64_t clusters = (total - data) / per_cluster;
    if (clusters < CLUSTERS_MIN || clusters > FAT_BAD - 2 ||
        (uint64_t)fat_size * (sector / 4) < clusters + 2)
        return FAT32_NOT_FAT32;

    v->block_size = bs;
    v->cluster_blocks = per_cluster;
    v->clusters = (uint32_t)clusters;
    v->root = get32(b + 44);
    v->fats = fats;
    v->active = flags & 0x80 ? flags & 0x0F : 0;
    v->fat_blocks = fat_size;
    v->fat_first = d->part_first + reserved;
    v->data_first = d->part_first + data;
    if (v->active >= fats)
        return FAT32_NOT_FAT32;
    return FAT32_OK;
}

static bool in_volume(const struct volume *v, uint32_t cluster)
{
    return cluster >= 2 && cluster - 2 < v->clusters;
}

static uint64_t cluster_block(const struct volume *v, uint32_t cluster)
{
    return v->data_first + (uint64_t)(cluster - 2) * v->cluster_blocks;
}

// The FAT entry of a cluster that is in the volume, from FAT `copy`.
static bool fat_get(struct volume *v, uint32_t copy, uint32_t cluster, uint32_t *out)
{
    uint32_t per_block = v->block_size / 4;
    uint64_t block = v->fat_first + (uint64_t)copy * v->fat_blocks + cluster / per_block;
    if (v->fat_at != block) {
        v->fat_at = 0;
        if (!read_blocks(v, block, v->scratch->fat))
            return false;
        v->fat_at = block;
    }
    *out = get32(v->scratch->fat + 4 * (size_t)(cluster % per_block)) & FAT_MASK;
    return true;
}

// ---- the directory walk ----

struct entry {
    uint32_t first, size;
    uint64_t block;
    uint32_t offset;
};

struct walk {
    struct volume *v;
    const struct fat32_want *want;
    uint32_t wants;
    uint32_t slots; // directory slots read so far
    // The first pass collects the wanted files; the second looks for cross links.
    bool looking;
    struct fat32_map *map;
    uint32_t first[FAT32_FILES_MAX];
    uint32_t ranges;
    uint64_t steps; // clusters followed by the second pass
};

// The long name being collected from the entries before a short one.
struct long_name {
    char text[LONG_CHARS + 1];
    uint8_t sum, next;
    bool whole;
};

static int upper(int c)
{
    return c >= 'a' && c <= 'z' ? c - 32 : c;
}

// Component `depth` of a path, or nullptr if the path has none there.
static const char *component(const char *path, unsigned depth, size_t *length, bool *last)
{
    for (;; path++) {
        size_t n = 0;
        while (path[n] && path[n] != '/')
            n++;
        if (!depth) {
            *length = n;
            *last = !path[n];
            return path;
        }
        if (!path[n])
            return nullptr;
        path += n;
        depth--;
    }
}

static bool name_is(const char *name, const char *want, size_t length)
{
    for (size_t i = 0; i < length; i++) {
        if (!name[i] || upper((unsigned char)name[i]) != upper((unsigned char)want[i]))
            return false;
    }
    return !name[length];
}

static void short_name(const uint8_t *e, char out[13])
{
    size_t n = 0;
    for (int i = 0; i < 8 && e[i] != ' '; i++)
        out[n++] = (char)(i == 0 && e[0] == 0x05 ? 0xE5 : e[i]);
    if (e[8] != ' ')
        out[n++] = '.';
    for (int i = 8; i < 11 && e[i] != ' '; i++)
        out[n++] = (char)e[i];
    out[n] = 0;
}

// One part of a long name. Characters outside ASCII become a byte that no path
// matches.
static void long_part(struct long_name *l, const uint8_t *e)
{
    static const uint8_t at[13] = {1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30};
    unsigned n = e[0] & 0x1F;
    if (e[0] & 0x40) {
        if (n < 1 || n > LONG_PARTS) {
            l->whole = false;
            l->next = 0;
            return;
        }
        memset(l->text, 0, sizeof l->text);
        l->sum = e[13];
        l->next = (uint8_t)n;
    }
    if (!l->next || n != l->next || e[13] != l->sum) {
        l->next = 0;
        l->whole = false;
        return;
    }
    for (int i = 0; i < 13; i++) {
        uint16_t c = get16(e + at[i]);
        l->text[(n - 1) * 13 + (unsigned)i] = (char)(c == 0xFFFF ? 0 : c > 0x7F ? 0x01 : c);
    }
    l->next--;
    l->whole = l->next == 0;
}

static uint8_t short_sum(const uint8_t *e)
{
    uint8_t sum = 0;
    for (int i = 0; i < 11; i++)
        sum = (uint8_t)((sum >> 1 | sum << 7) + e[i]);
    return sum;
}

// The range of a file of the map holding `cluster`, or nullptr. The ranges are
// sorted and do not overlap.
static const uint32_t *range_of(const struct walk *w, uint32_t cluster)
{
    const struct fat32_scratch *s = w->v->scratch;
    uint32_t low = 0, high = w->ranges;
    while (low < high) {
        uint32_t mid = low + (high - low) / 2;
        if (cluster < s->range[mid].first)
            high = mid;
        else if (cluster - s->range[mid].first >= s->range[mid].count)
            low = mid + 1;
        else
            return &s->range[mid].file;
    }
    return nullptr;
}

// Second pass, one chain that is not a directory's: none of its clusters may be
// the map's, unless this is that file's own entry. A broken chain ends it.
static enum fat32_error check_file(struct walk *w, const struct entry *at)
{
    struct volume *v = w->v;
    uint32_t cluster = at->first;
    for (uint32_t n = 0; in_volume(v, cluster); n++) {
        // A loop, or chains that share clusters among themselves.
        if (n == v->clusters || ++w->steps > 2 * (uint64_t)v->clusters)
            return FAT32_LIMIT;
        const uint32_t *file = range_of(w, cluster);
        if (file) {
            const struct fat32_file *f = &w->map->file[*file];
            if (f->dir_block != at->block || f->dir_offset != at->offset)
                return FAT32_CROSS_LINK;
        }
        if (!fat_get(v, v->active, cluster, &cluster))
            return FAT32_IO;
    }
    return FAT32_OK;
}

static enum fat32_error walk_directory(struct walk *w, uint32_t cluster, unsigned depth,
                                       uint32_t mask);

// A short entry: the name, long or short, is matched against the wanted paths
// that led here.
static enum fat32_error take_entry(struct walk *w, const uint8_t *e, const struct entry *at,
                                   const char *longer, unsigned depth, uint32_t mask)
{
    bool directory = e[11] & ATTR_DIRECTORY;
    char shorter[13];
    short_name(e, shorter);
    if (directory && (name_is(shorter, ".", 1) || name_is(shorter, "..", 2)))
        return FAT32_OK;

    uint32_t below = 0;
    for (uint32_t i = 0; i < w->wants; i++) {
        if (!(mask & UINT32_C(1) << i))
            continue;
        size_t length;
        bool last;
        const char *part = component(w->want[i].path, depth, &length, &last);
        if (!part || !(name_is(shorter, part, length) || (longer && name_is(longer, part, length))))
            continue;
        if (!last) {
            if (directory)
                below |= UINT32_C(1) << i;
        } else if (!directory && w->looking) {
            struct fat32_file *f = &w->map->file[i];
            if (f->present)
                return FAT32_TWICE;
            f->present = true;
            f->capacity = at->size;
            f->dir_block = at->block;
            f->dir_offset = at->offset;
            w->first[i] = at->first;
        }
    }

    if (directory) {
        // The first pass goes only where a wanted path leads.
        if (w->looking && !below)
            return FAT32_OK;
        if (depth == FAT32_DEPTH_MAX)
            return FAT32_LIMIT;
        return walk_directory(w, at->first, depth + 1, below);
    }
    return w->looking ? FAT32_OK : check_file(w, at);
}

// `depth` is 0 for the root, and at most FAT32_DEPTH_MAX.
static enum fat32_error walk_directory(struct walk *w, uint32_t cluster, unsigned depth,
                                       uint32_t mask)
{
    struct volume *v = w->v;
    struct long_name longer = {};
    uint8_t *b = v->scratch->dir;
    uint32_t n = 0;
    for (;;) {
        if (!in_volume(v, cluster) || n++ == v->clusters)
            return FAT32_DIRECTORY;
        if (!w->looking && range_of(w, cluster))
            return FAT32_CROSS_LINK;
        for (uint32_t i = 0; i < v->cluster_blocks; i++) {
            uint64_t block = cluster_block(v, cluster) + i;
            if (!read_blocks(v, block, b))
                return FAT32_IO;
            for (uint32_t offset = 0; offset < v->block_size; offset += ENTRY) {
                const uint8_t *e = b + offset;
                if (e[0] == 0)
                    return FAT32_OK;
                if (w->slots == FAT32_ENTRIES_MAX)
                    return FAT32_LIMIT;
                w->slots++;
                if (e[0] == 0xE5) {
                    longer.whole = false;
                    longer.next = 0;
                    continue;
                }
                if ((e[11] & ATTR_LONG_MASK) == ATTR_LONG) {
                    long_part(&longer, e);
                    continue;
                }
                bool has_long = longer.whole && longer.sum == short_sum(e);
                longer.whole = false;
                longer.next = 0;
                if (e[11] & ATTR_VOLUME)
                    continue;
                const struct entry at = {
                    .first = (uint32_t)get16(e + 20) << 16 | get16(e + 26),
                    .size = get32(e + 28),
                    .block = block,
                    .offset = offset,
                };
                bool directory = e[11] & ATTR_DIRECTORY;
                enum fat32_error err =
                    take_entry(w, e, &at, has_long ? longer.text : nullptr, depth, mask);
                if (err != FAT32_OK)
                    return err;
                // A walk below used the same buffer.
                if (directory && !read_blocks(v, block, b))
                    return FAT32_IO;
            }
        }
        if (!fat_get(v, v->active, cluster, &cluster))
            return FAT32_IO;
        if (cluster >= FAT_END)
            return FAT32_OK;
    }
}

// ---- the files of the map ----

// Follows one wanted file's chain into extents, and adds its ranges, unsorted.
static enum fat32_error follow(struct walk *w, uint32_t index)
{
    struct volume *v = w->v;
    struct fat32_scratch *s = v->scratch;
    struct fat32_file *f = &w->map->file[index];
    uint64_t cluster_bytes = (uint64_t)v->cluster_blocks * v->block_size;
    uint64_t need = (f->capacity + cluster_bytes - 1) / cluster_bytes;
    uint32_t cluster = w->first[index];
    if (!need)
        return cluster ? FAT32_LONG_CHAIN : FAT32_OK;
    if (need > v->clusters)
        return FAT32_SHORT_CHAIN;
    if (!cluster)
        return FAT32_SHORT_CHAIN;

    uint32_t first = 0, run = 0;
    for (uint64_t n = 0; n < need; n++) {
        if (cluster >= FAT_END)
            return FAT32_SHORT_CHAIN;
        if (!in_volume(v, cluster))
            return FAT32_BAD_CLUSTER;
        uint32_t next, other;
        if (!fat_get(v, v->active, cluster, &next))
            return FAT32_IO;
        for (uint32_t copy = 0; copy < v->fats; copy++) {
            if (copy == v->active)
                continue;
            if (!fat_get(v, copy, cluster, &other))
                return FAT32_IO;
            if (other != next)
                return FAT32_FATS_DIFFER;
        }
        if (next == 0 || next == FAT_BAD)
            return FAT32_BAD_CLUSTER;

        if (run && cluster == first + run) {
            run++;
        } else {
            if (run) {
                if (f->extents == FAT32_EXTENTS_MAX - 1)
                    return FAT32_EXTENTS;
                s->range[w->ranges].first = first;
                s->range[w->ranges].count = run;
                s->range[w->ranges++].file = index;
                f->extents++;
            }
            first = cluster;
            run = 1;
        }
        // Each extent is filled in when its run ends; a cluster count fits,
        // because need does.
        f->extent[f->extents] = (struct fat32_extent){
            .block = cluster_block(v, first),
            .count = run * v->cluster_blocks,
        };
        cluster = next;
    }
    s->range[w->ranges].first = first;
    s->range[w->ranges].count = run;
    s->range[w->ranges++].file = index;
    f->extents++;
    if (cluster >= FAT_END)
        return FAT32_OK;
    return in_volume(v, cluster) ? FAT32_LONG_CHAIN : FAT32_BAD_CLUSTER;
}

// Sorts the ranges, and refuses any two that share a cluster.
static enum fat32_error sort_ranges(struct walk *w)
{
    struct fat32_scratch *s = w->v->scratch;
    for (uint32_t i = 1; i < w->ranges; i++) {
        auto r = s->range[i];
        uint32_t j = i;
        for (; j && s->range[j - 1].first > r.first; j--)
            s->range[j] = s->range[j - 1];
        s->range[j] = r;
    }
    for (uint32_t i = 1; i < w->ranges; i++) {
        if (s->range[i].first - s->range[i - 1].first < s->range[i - 1].count)
            return FAT32_CROSS_LINK;
    }
    return FAT32_OK;
}

static enum fat32_error build(struct walk *w)
{
    struct volume *v = w->v;
    enum fat32_error e = open_volume(v);
    if (e != FAT32_OK)
        return e;
    w->map->block_size = v->block_size;
    uint32_t all = w->wants == 32 ? UINT32_MAX : (UINT32_C(1) << w->wants) - 1;

    w->looking = true;
    e = walk_directory(w, v->root, 0, all);
    for (uint32_t i = 0; e == FAT32_OK && i < w->wants; i++) {
        if (w->map->file[i].present)
            e = follow(w, i);
    }
    if (e == FAT32_OK)
        e = sort_ranges(w);
    if (e != FAT32_OK)
        return e;

    w->looking = false;
    w->slots = 0;
    return walk_directory(w, v->root, 0, 0);
}

enum fat32_error fat32_map_build(const struct fat32_disk *disk, const struct fat32_want *want,
                                 uint32_t count, struct fat32_scratch *scratch,
                                 struct fat32_map *out)
{
    memset(out, 0, sizeof *out);
    if (count > FAT32_FILES_MAX)
        return FAT32_BAD_ARGUMENT;
    for (uint32_t i = 0; i < count; i++) {
        if (!want[i].path || !want[i].path[0])
            return FAT32_BAD_ARGUMENT;
    }
    struct volume v = {.disk = disk, .scratch = scratch};
    struct walk w = {.v = &v, .want = want, .wants = count, .map = out};
    out->count = count;
    enum fat32_error e = build(&w);
    if (e != FAT32_OK)
        memset(out, 0, sizeof *out);
    return e;
}

const char *fat32_error_text(enum fat32_error e)
{
    static const char *const text[] = {
        [FAT32_OK] = "ok",
        [FAT32_BAD_ARGUMENT] = "bad argument",
        [FAT32_IO] = "read error",
        [FAT32_NOT_FAT32] = "not a FAT32 volume",
        [FAT32_SECTOR_SIZE] = "sector size is not the disk's block size",
        [FAT32_OUTSIDE] = "volume is larger than its partition",
        [FAT32_SHORT_CHAIN] = "a chain is shorter than its file",
        [FAT32_LONG_CHAIN] = "a chain is longer than its file",
        [FAT32_BAD_CLUSTER] = "a chain has a free, bad or impossible cluster",
        [FAT32_CROSS_LINK] = "cross-linked clusters",
        [FAT32_EXTENTS] = "a file is in too many pieces",
        [FAT32_FATS_DIFFER] = "the FATs differ",
        [FAT32_DIRECTORY] = "a directory is damaged",
        [FAT32_TWICE] = "a name is there twice",
        [FAT32_LIMIT] = "the volume is past the walk's limits",
    };
    return (unsigned)e < sizeof text / sizeof *text ? text[e] : "unknown error";
}

uint32_t fat32_blocks(const struct fat32_file *f, uint32_t block_size)
{
    return block_size ? (uint32_t)(((uint64_t)f->capacity + block_size - 1) / block_size) : 0;
}

bool fat32_locate(const struct fat32_file *f, uint32_t block_size, uint32_t index, uint64_t *block,
                  uint32_t *run)
{
    uint32_t blocks = fat32_blocks(f, block_size);
    if (!f->present || index >= blocks)
        return false;
    uint32_t left = blocks - index;
    for (uint32_t i = 0; i < f->extents; i++) {
        if (index < f->extent[i].count) {
            uint32_t here = f->extent[i].count - index;
            *block = f->extent[i].block + index;
            *run = here < left ? here : left;
            return true;
        }
        index -= f->extent[i].count;
    }
    return false;
}

bool fat32_rotatable(const struct fat32_file *boot, const struct fat32_file *old,
                     const struct fat32_file *new_)
{
    return boot->present && old->present && new_->present && boot->capacity &&
           boot->capacity == old->capacity && boot->capacity == new_->capacity &&
           boot->dir_block == old->dir_block && boot->dir_block == new_->dir_block &&
           boot->dir_offset != old->dir_offset && boot->dir_offset != new_->dir_offset &&
           old->dir_offset != new_->dir_offset;
}

bool fat32_rotate(uint8_t *dir_block, uint32_t block_size, const struct fat32_file *boot,
                  const struct fat32_file *old, const struct fat32_file *new_)
{
    if (!fat32_rotatable(boot, old, new_) || boot->dir_offset > block_size - ENTRY ||
        old->dir_offset > block_size - ENTRY || new_->dir_offset > block_size - ENTRY)
        return false;
    uint8_t *b = dir_block + boot->dir_offset, *o = dir_block + old->dir_offset,
            *n = dir_block + new_->dir_offset;
    uint16_t high[3] = {get16(b + 20), get16(o + 20), get16(n + 20)};
    uint16_t low[3] = {get16(b + 26), get16(o + 26), get16(n + 26)};
    put16(b + 20, high[2]);
    put16(b + 26, low[2]);
    put16(o + 20, high[0]);
    put16(o + 26, low[0]);
    put16(n + 20, high[1]);
    put16(n + 26, low[1]);
    return true;
}
