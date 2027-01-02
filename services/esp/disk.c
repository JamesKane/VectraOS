// SPDX-License-Identifier: BSD-2-Clause
// The boot disk by a port session (drivers §3.9). One request at a time, waited
// for, so a flush is sent only when every write before it is answered (M05-3
// §5). A disk that goes away ends this instance: the next one reads it again.
#include <drvclass/block.h>
#include <rt/format.h>
#include <rt/string.h>
#include "esp.h"

#define UNITS 16
#define PAGES PORT_PAGES
#define WAIT (UINT64_C(60) * 1000000000)

struct unit {
    struct port port;
    struct handle service;
    unsigned buffer;
    uint8_t *at;
    uint32_t block_size;
    uint64_t blocks, tag;
    bool read_only; // as the driver says of it
};

// One holds the boot disk once it is found, the other whatever is being looked
// at. A unit is never moved: its port stays where it was opened.
static struct unit units[2];
static const struct unit *boot_unit; // null until found

// Small reads, widened: the map follows a file's chain a block of the FAT at a
// time, in both FATs by turns. Any write empties them, so that what is read back
// after one comes from the device.
#define AHEAD 64u // blocks
#define WINDOWS 4
static struct window {
    const struct unit *unit; // null: empty
    uint64_t first, used;
    uint32_t count;
    uint8_t data[AHEAD * FAT32_BLOCK_MAX];
} windows[WINDOWS];
static uint64_t uses;

static void forget(void)
{
    for (unsigned i = 0; i < WINDOWS; i++)
        windows[i].unit = nullptr;
}

static bool request(struct unit *u, uint32_t op, uint64_t block, uint32_t bytes)
{
    struct queue_cqe done = {};
    uint64_t tag = ++u->tag;
    // The port counts in sectors, which are this disk's blocks.
    if (!port_submit(&u->port, op, block, u->buffer, 0, bytes, tag) ||
        !port_wait(&u->port, &done, esp_now() + WAIT) || done.tag != tag ||
        done.status == PORT_ERROR_GONE) {
        // Of a disk only being looked at, no answer is a no.
        if (u != boot_unit)
            return false;
        // What the device has or has not done is not known.
        vx_exits(1, "esp: the disk does not answer");
    }
    return !done.status && done.count == bytes;
}

static bool disk_read_direct(struct unit *u, uint64_t block, uint32_t count, void *out);

static bool disk_read(void *ctx, uint64_t block, uint32_t count, void *out)
{
    struct unit *u = ctx;
    uint64_t first = block - block % AHEAD;
    if (block >= u->blocks || count > u->blocks - block || count >= AHEAD ||
        count > first + AHEAD - block)
        return disk_read_direct(u, block, count, out);
    struct window *w = &windows[0];
    for (unsigned i = 0; i < WINDOWS; i++) {
        if (windows[i].unit == u && windows[i].first == first) {
            w = &windows[i];
            break;
        }
        if (windows[i].used < w->used)
            w = &windows[i];
    }
    if (w->unit != u || w->first != first) {
        uint32_t n = u->blocks - first < AHEAD ? (uint32_t)(u->blocks - first) : AHEAD;
        w->unit = nullptr;
        if (!disk_read_direct(u, first, n, w->data))
            return disk_read_direct(u, block, count, out); // just what was asked
        w->unit = u;
        w->first = first;
        w->count = n;
    }
    w->used = ++uses;
    memcpy(out, w->data + (size_t)(block - first) * u->block_size, (size_t)count * u->block_size);
    return true;
}

static bool disk_read_direct(struct unit *u, uint64_t block, uint32_t count, void *out)
{
    uint32_t most = PAGES * VX_PAGE_SIZE / u->block_size;
    while (count) {
        uint32_t n = count < most ? count : most;
        if (block > u->blocks || n > u->blocks - block ||
            !request(u, BLOCK_OP_READ, block, n * u->block_size))
            return false;
        memcpy(out, u->at, (size_t)n * u->block_size);
        out = (uint8_t *)out + (size_t)n * u->block_size;
        block += n;
        count -= n;
    }
    return true;
}

static bool disk_write(void *ctx, uint64_t block, uint32_t count, const void *data)
{
    struct unit *u = ctx;
    uint32_t most = PAGES * VX_PAGE_SIZE / u->block_size;
    forget();
    while (count) {
        uint32_t n = count < most ? count : most;
        if (block > u->blocks || n > u->blocks - block)
            return false;
        memcpy(u->at, data, (size_t)n * u->block_size);
        if (!request(u, BLOCK_OP_WRITE, block, n * u->block_size))
            return false;
        data = (const uint8_t *)data + (size_t)n * u->block_size;
        block += n;
        count -= n;
    }
    return true;
}

static bool disk_flush(void *ctx)
{
    return request(ctx, BLOCK_OP_FLUSH, 0, 0);
}

static void shut(struct unit *u)
{
    forget();
    port_close(&u->port);
    if (u->service.value)
        vx_close(&u->service);
    *u = (struct unit){};
}

static bool open_unit(struct ns *ns, const char *name, struct unit *u)
{
    char path[64];
    size_t n = vx_snprintf(path, sizeof path, "/dev/block/%s", name);
    path[n < sizeof path ? n : sizeof path - 1] = '\0';
    *u = (struct unit){};
    if (ns_connect(ns, path, &u->service))
        return false;
    uint64_t sectors = 0, size = 0, flags = 0;
    if (port_open(&u->port, vx_self(), u->service)) {
        vx_close(&u->service);
        return false;
    }
    if (port_info(&u->port, &sectors, &size, &flags) || size < 512 || size > FAT32_BLOCK_MAX ||
        (size & (size - 1)) || port_buffer(&u->port, PAGES, &u->buffer, &u->at)) {
        shut(u);
        return false;
    }
    u->block_size = (uint32_t)size;
    u->blocks = sectors;
    u->read_only = flags & BLOCK_F_READ_ONLY;
    return true;
}

struct names {
    unsigned count;
    char name[UNITS][32];
};

static void see(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    struct names *names = ctx;
    size_t n = strlen(name);
    // block<n>: the directory has other files.
    if (n > 5 && !memcmp(name, "block", 5) && names->count < UNITS && n < sizeof names->name[0])
        memcpy(names->name[names->count++], name, n + 1);
}

bool disk_find(struct ns *ns, const uint8_t partition[16], struct esp_disk *disk,
               struct esp_place *place, bool *read_only, const char **why)
{
    static struct names names;
    static uint8_t buffer[ESP_PROBE_BYTES];
    names.count = 0;
    *why = "no boot disk found";
    boot_unit = nullptr;
    if (ns_list(ns, "/dev/block", see, &names))
        return false;
    unsigned matches = 0;
    for (unsigned i = 0; i < names.count; i++) {
        struct unit *u = boot_unit == &units[0] ? &units[1] : &units[0];
        if (!open_unit(ns, names.name[i], u))
            continue;
        struct esp_disk d = {disk_read, disk_write, disk_flush, u, u->block_size, u->blocks};
        struct esp_place at;
        if (!esp_probe(&d, partition, buffer, &at)) {
            shut(u);
            continue;
        }
        matches++;
        if (boot_unit) {
            shut(u);
            continue;
        }
        boot_unit = u;
        *read_only = u->read_only;
        *disk = d;
        *place = at;
    }
    if (matches > 1) {
        shut(boot_unit == &units[0] ? &units[0] : &units[1]);
        boot_unit = nullptr;
        *why = "two disks have the boot partition";
        return false;
    }
    return boot_unit;
}
