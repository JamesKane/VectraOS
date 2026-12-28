// SPDX-License-Identifier: BSD-2-Clause
// The heap over mem_create and map. Small blocks come in power-of-two sizes,
// each size with a free list, carved from chunks that are kept; a large block
// is a mapping of its own, unmapped when freed.
#include <rt/panic.h>
#include <rt/string.h>
#include <urt/lock.h>
#include "internal.h"

enum {
    SMALLEST = 5, // 32 bytes, header included
    LARGEST = 15, // 32 KiB
    CHUNK = 64 * 1024,
};

#define USED UINT64_C(0x7EAB10C5)
#define FREE UINT64_C(0xF4EEB10C)

struct header {
    uint64_t size; // of the whole block
    uint64_t state;
};
static_assert(sizeof(struct header) == 16);

struct block {
    struct header header;
    struct block *next; // while free
};

static struct vx_mutex lock;
static struct block *free_list[LARGEST + 1];
static char *chunk;
static size_t chunk_left;

static void *pages(size_t size)
{
    struct handle m;
    uint64_t at = 0;
    if (vx_mem_create(size / PAGE, 0, 0, &m) != VX_OK)
        return nullptr;
    if (vx_map(vx_self(), m, 0, size, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        at = 0;
    vx_close(&m); // the mapping holds it
    return (void *)(uintptr_t)at;
}

static struct block *small(unsigned order)
{
    size_t size = (size_t)1 << order;
    vx_mutex_lock(&lock);
    struct block *b = free_list[order];
    if (b) {
        free_list[order] = b->next;
    } else {
        if (chunk_left < size) {
            // What is left of the old chunk is not used.
            chunk = pages(CHUNK);
            chunk_left = chunk ? CHUNK : 0;
        }
        if (chunk_left >= size) {
            b = (struct block *)chunk;
            chunk += size;
            chunk_left -= size;
        }
    }
    vx_mutex_unlock(&lock);
    return b;
}

void *vx_alloc(size_t size)
{
    if (size > SIZE_MAX / 2)
        return nullptr;
    size_t whole = size + sizeof(struct header);
    struct block *b;
    if (whole <= (size_t)1 << LARGEST) {
        unsigned order = SMALLEST;
        while ((size_t)1 << order < whole)
            order++;
        whole = (size_t)1 << order;
        b = small(order);
        if (b)
            memset((char *)b + sizeof b->header, 0, whole - sizeof b->header);
    } else {
        whole = (whole + PAGE - 1) / PAGE * PAGE;
        b = pages(whole); // demand-zero
    }
    if (!b)
        return nullptr;
    b->header = (struct header){whole, USED};
    return (char *)b + sizeof b->header;
}

void vx_free(void *p)
{
    if (!p)
        return;
    struct block *b = (void *)((char *)p - sizeof(struct header));
    if (b->header.state != USED)
        panic("vx_free of %p, which is not an allocated block", p);
    size_t whole = b->header.size;
    if (whole > (size_t)1 << LARGEST) {
        vx_unmap(vx_self(), (uintptr_t)b, whole);
        return;
    }
    unsigned order = (unsigned)__builtin_ctzll(whole);
    b->header.state = FREE;
    vx_mutex_lock(&lock);
    b->next = free_list[order];
    free_list[order] = b;
    vx_mutex_unlock(&lock);
}
