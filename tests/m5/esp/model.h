// SPDX-License-Identifier: BSD-2-Clause
// A disk that loses power (M05-3 §4.1): a block being written may hold
// anything; one written and flushed holds its new value; one written and not
// flushed holds old, new or anything; other blocks are untouched. A run records
// its writes and flushes, and is then cut at each of them.
#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <espcore/espcore.h>
#include <image/image.h>
#include <sha256/sha256.h>

#define BS 512u
#define DISK_BLOCKS (IMAGE_SIZE / BS)
#define OVERLAY_MAX 512
#define OPS_MAX 1024
#define OP_BLOCKS 64

static uint8_t *base; // the image as made, never changed

// Blocks that differ from the base: what the device says now.
struct overlay {
    unsigned count;
    struct {
        uint32_t block;
        uint8_t data[BS];
    } e[OVERLAY_MAX];
};

static const uint8_t *overlay_at(const struct overlay *o, uint64_t block)
{
    for (unsigned i = 0; i < o->count; i++) {
        if (o->e[i].block == block)
            return o->e[i].data;
    }
    return base + block * BS;
}

static void overlay_put(struct overlay *o, uint64_t block, const uint8_t *data)
{
    for (unsigned i = 0; i < o->count; i++) {
        if (o->e[i].block == block) {
            memcpy(o->e[i].data, data, BS);
            return;
        }
    }
    if (o->count == OVERLAY_MAX)
        abort();
    o->e[o->count].block = (uint32_t)block;
    memcpy(o->e[o->count++].data, data, BS);
}

struct op {
    bool flush;
    uint64_t block;
    uint32_t count;
    uint8_t *data;
};

struct trace {
    unsigned count;
    struct op op[OPS_MAX];
};

// The live disk: reads see the cache.
struct disk {
    struct overlay cache;
    struct trace *trace;
    unsigned dies_after; // ops that succeed; the rest fail
    unsigned fail_flush; // flush number that fails once, from 1
    unsigned flushes, done;
};

static bool disk_read(void *ctx, uint64_t block, uint32_t count, void *out)
{
    struct disk *d = ctx;
    if (block >= DISK_BLOCKS || count > DISK_BLOCKS - block)
        return false;
    for (uint32_t i = 0; i < count; i++)
        memcpy((uint8_t *)out + (size_t)i * BS, overlay_at(&d->cache, block + i), BS);
    return true;
}

static bool record_op(struct disk *d, struct op op)
{
    if (d->done >= d->dies_after)
        return false;
    d->done++;
    if (d->trace->count == OPS_MAX)
        abort();
    d->trace->op[d->trace->count++] = op;
    return true;
}

static bool disk_write(void *ctx, uint64_t block, uint32_t count, const void *data)
{
    struct disk *d = ctx;
    if (block >= DISK_BLOCKS || count > DISK_BLOCKS - block || !count || count > OP_BLOCKS)
        return false;
    uint8_t *copy = malloc((size_t)count * BS);
    memcpy(copy, data, (size_t)count * BS);
    if (!record_op(d, (struct op){false, block, count, copy})) {
        free(copy);
        return false;
    }
    for (uint32_t i = 0; i < count; i++)
        overlay_put(&d->cache, block + i, copy + (size_t)i * BS);
    return true;
}

static bool disk_flush(void *ctx)
{
    struct disk *d = ctx;
    if (++d->flushes == d->fail_flush)
        return false;
    return record_op(d, (struct op){.flush = true});
}

static struct esp_disk disk_of(struct disk *d)
{
    return (struct esp_disk){disk_read, disk_write, disk_flush, d, BS, DISK_BLOCKS};
}

static void disk_start(struct disk *d, struct trace *t)
{
    memset(d, 0, sizeof *d);
    d->trace = t;
    d->dies_after = OPS_MAX;
}

static void trace_clear(struct trace *t)
{
    for (unsigned i = 0; i < t->count; i++)
        free(t->op[i].data);
    t->count = 0;
}

// ---- cuts ----

// A state of the platter, and what the checker is told of the cut.
typedef bool check_fn(void *ctx, const struct overlay *state, unsigned cut);

static uint64_t seed = 0x2545F4914F6CDD1Du;

static uint32_t rnd(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (uint32_t)seed;
}

struct unflushed {
    unsigned count;
    struct {
        uint64_t block;
        const uint8_t *latest;
    } e[256];
};

static void unflushed_add(struct unflushed *u, uint64_t block, const uint8_t *data)
{
    for (unsigned i = 0; i < u->count; i++) {
        if (u->e[i].block == block) {
            u->e[i].latest = data;
            return;
        }
    }
    if (u->count == 256)
        abort();
    u->e[u->count].block = block;
    u->e[u->count++].latest = data;
}

static unsigned long long cases_tried;

// One state: choice[i] is 0 for the flushed value, 1 for the written, 2 for
// junk.
static bool one(const struct overlay *durable, const struct unflushed *u, const uint8_t *choice,
                unsigned cut, check_fn *check, void *ctx)
{
    static struct overlay state;
    state = *durable;
    for (unsigned i = 0; i < u->count; i++) {
        if (choice[i] == 1) {
            overlay_put(&state, u->e[i].block, u->e[i].latest);
        } else if (choice[i] == 2) {
            uint8_t junk[BS];
            for (unsigned k = 0; k < BS; k++)
                junk[k] = (uint8_t)rnd();
            overlay_put(&state, u->e[i].block, junk);
        }
    }
    cases_tried++;
    return check(ctx, &state, cut);
}

// What the platter held when the trace was begun.
static struct overlay platter;

// Cuts the run during every op, and after the last. Returns the number of
// states the check refused, stopping at the first when `stop`.
static unsigned cut_everywhere(const struct trace *t, unsigned samples, bool stop, check_fn *check,
                               void *ctx)
{
    static struct overlay durable;
    static struct unflushed u;
    durable = platter;
    u.count = 0;
    unsigned bad = 0;
    for (unsigned i = 0; i <= t->count && !(bad && stop); i++) {
        // What is in flight joins what is not flushed.
        static struct unflushed at;
        at = u;
        if (i < t->count && !t->op[i].flush) {
            for (uint32_t k = 0; k < t->op[i].count; k++)
                unflushed_add(&at, t->op[i].block + k, t->op[i].data + (size_t)k * BS);
        }
        static uint8_t choice[256];
        unsigned n = at.count;
        if (n <= 8) {
            unsigned all = 1;
            for (unsigned k = 0; k < n; k++)
                all *= 3;
            for (unsigned c = 0; c < all && !(bad && stop); c++) {
                for (unsigned k = 0, x = c; k < n; k++, x /= 3)
                    choice[k] = (uint8_t)(x % 3);
                bad += !one(&durable, &at, choice, i, check, ctx);
            }
        } else {
            // The edges, each block alone against the rest, then at random.
            for (unsigned a = 0; a < 3; a++) {
                for (unsigned b = 0; b < 3; b++) {
                    for (unsigned k = 0; k < (a == b ? 1 : n) && !(bad && stop); k++) {
                        memset(choice, (int)a, n);
                        choice[k] = (uint8_t)b;
                        bad += !one(&durable, &at, choice, i, check, ctx);
                    }
                }
            }
            for (unsigned s = 0; s < samples && !(bad && stop); s++) {
                for (unsigned k = 0; k < n; k++)
                    choice[k] = (uint8_t)(rnd() % 3);
                bad += !one(&durable, &at, choice, i, check, ctx);
            }
        }
        if (i == t->count)
            break;
        if (t->op[i].flush) {
            for (unsigned k = 0; k < u.count; k++)
                overlay_put(&durable, u.e[k].block, u.e[k].latest);
            u.count = 0;
        } else {
            for (uint32_t k = 0; k < t->op[i].count; k++)
                unflushed_add(&u, t->op[i].block + k, t->op[i].data + (size_t)k * BS);
        }
    }
    return bad;
}
