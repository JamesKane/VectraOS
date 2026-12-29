// SPDX-License-Identifier: BSD-2-Clause
// Thread-local storage (system §11.5). The images loaded at start have their
// blocks at fixed offsets from the thread pointer. A library opened later has a
// block of its own in every thread, made when it is opened or when the thread
// is, and found through the thread's vector: so the resolver only reads.
#include <rt/string.h>
#include "ld.h"

enum { THREADS_MAX = 260 };

// At the thread pointer: on arm64 the vector, then a spare word, with the
// static blocks above; on amd64 the pointer to itself and the vector, with the
// static blocks below.
static struct {
    struct handle self;
    struct vx_mutex lock;
    struct image *pinned[IMAGES_MAX];
    unsigned pinned_count;
    size_t end, align; // of the static area: bytes from the thread pointer
    struct {
        const uint8_t *init;
        size_t file_size, size;
    } opened[IMAGES_MAX]; // size 0: none
    uint64_t threads[THREADS_MAX];
} tls;

void tls_resolve_static(void);
void tls_resolve_opened(void);

// A descriptor is called with its own address (x0, rax) and returns the offset
// from the thread pointer, keeping every other register.
#if defined(__aarch64__)
__asm__(".text\n"
        ".p2align 2\n"
        "tls_resolve_static:\n"
        "  ldr x0, [x0, #8]\n"
        "  ret\n"
        "tls_resolve_opened:\n" // the argument: the slot, and the offset below it
        "  stp x1, x2, [sp, #-16]!\n"
        "  ldr x0, [x0, #8]\n"
        "  mrs x1, tpidr_el0\n"
        "  ldr x1, [x1]\n"
        "  lsr x2, x0, #48\n"
        "  ldr x1, [x1, x2, lsl #3]\n"
        "  and x0, x0, #0xffffffffffff\n"
        "  add x0, x0, x1\n"
        "  mrs x1, tpidr_el0\n"
        "  sub x0, x0, x1\n"
        "  ldp x1, x2, [sp], #16\n"
        "  ret\n");
#else
__asm__(".text\n"
        "tls_resolve_static:\n"
        "  movq 8(%rax), %rax\n"
        "  retq\n"
        "tls_resolve_opened:\n"
        "  pushq %rcx\n"
        "  pushq %rdx\n"
        "  movq 8(%rax), %rax\n"
        "  movq %rax, %rcx\n"
        "  shrq $48, %rcx\n"
        "  movq %fs:8, %rdx\n"
        "  movq (%rdx,%rcx,8), %rdx\n"
        "  shlq $16, %rax\n"
        "  shrq $16, %rax\n"
        "  addq %rdx, %rax\n"
        "  subq %fs:0, %rax\n"
        "  popq %rdx\n"
        "  popq %rcx\n"
        "  retq\n");
#endif

static size_t round_up(size_t n, size_t to)
{
    return (n + to - 1) / to * to;
}

static uint64_t thread_pointer(void)
{
    uint64_t p;
#if defined(__aarch64__)
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(p));
#else
    __asm__ volatile("movq %%fs:0, %0" : "=r"(p));
#endif
    return p;
}

static uint64_t *vector(uint64_t pointer)
{
#if defined(__aarch64__)
    return *(uint64_t **)(uintptr_t)pointer;
#else
    return *(uint64_t **)(uintptr_t)(pointer + 8);
#endif
}

void tls_start(struct handle self)
{
    tls.self = self;
}

void tls_layout(struct image *const *images, unsigned count)
{
#if defined(__aarch64__)
    tls.end = 16;
#else
    tls.end = 0;
#endif
    tls.align = 16;
    for (unsigned i = 0; i < count; i++) {
        struct image *m = images[i];
        tls.pinned[tls.pinned_count++] = m;
        const struct elf_tls *t = &m->elf.tls;
        if (!t->size)
            continue;
        tls.align = t->align > tls.align ? t->align : tls.align;
        // The linker put the program's block, which comes first, exactly here.
#if defined(__aarch64__)
        m->tls_offset = round_up(tls.end, t->align);
        tls.end = m->tls_offset + t->size;
#else
        tls.end = round_up(tls.end + t->size, t->align);
        m->tls_offset = tls.end;
#endif
    }
}

#if defined(__aarch64__)
static size_t below(void)
{
    return 0;
}
static size_t vector_at(void) // from the thread pointer
{
    return round_up(tls.end, 16);
}
#else
static size_t below(void)
{
    return round_up(tls.end, tls.align);
}
static size_t vector_at(void)
{
    return 16;
}
#endif

size_t tls_size(size_t *align)
{
    *align = tls.align;
    return below() + vector_at() + IMAGES_MAX * sizeof(uint64_t);
}

uint64_t tls_static_offset(const struct image *target, uint64_t offset)
{
#if defined(__aarch64__)
    return target->tls_offset + offset;
#else
    return offset - target->tls_offset;
#endif
}

void tls_descriptor(uint64_t out[2], const struct image *target, unsigned slot, uint64_t offset)
{
    if (target->pinned) {
        out[0] = (uintptr_t)tls_resolve_static;
        out[1] = tls_static_offset(target, offset);
    } else {
        out[0] = (uintptr_t)tls_resolve_opened;
        out[1] = (uint64_t)slot << 48 | offset;
    }
}

void *tls_address(const struct image *target, unsigned slot, uint64_t offset)
{
    uint64_t pointer = thread_pointer();
    if (target->pinned)
        return (void *)(uintptr_t)(pointer + tls_static_offset(target, offset));
    return (void *)(uintptr_t)(vector(pointer)[slot] + offset);
}

static uint64_t block_new(unsigned slot)
{
    size_t size = round_up(tls.opened[slot].size, PAGE);
    struct handle memory;
    uint64_t at = 0;
    if (vx_mem_create(size / PAGE, 0, 0, &memory) != VX_OK)
        return 0;
    if (vx_map(tls.self, memory, 0, size, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        at = 0;
    vx_close(&memory);
    if (at)
        memcpy((void *)(uintptr_t)at, tls.opened[slot].init, tls.opened[slot].file_size);
    return at;
}

static void block_free(uint64_t pointer, unsigned slot)
{
    uint64_t *v = vector(pointer);
    if (v[slot])
        vx_unmap(tls.self, v[slot], round_up(tls.opened[slot].size, PAGE));
    v[slot] = 0;
}

bool tls_make(void *block, uint64_t *out)
{
    uint8_t *pointer = (uint8_t *)block + below();
    uint64_t *v = (uint64_t *)(void *)(pointer + vector_at());
    for (unsigned i = 0; i < tls.pinned_count; i++) {
        const struct image *m = tls.pinned[i];
        if (!m->elf.tls.size)
            continue;
        memcpy(pointer + (int64_t)tls_static_offset(m, 0),
               (const void *)(uintptr_t)(m->base + m->elf.tls.offset), m->elf.tls.file_size);
    }
#if defined(__aarch64__)
    *(uint64_t *)(void *)pointer = (uintptr_t)v;
#else
    ((uint64_t *)(void *)pointer)[0] = (uintptr_t)pointer;
    ((uint64_t *)(void *)pointer)[1] = (uintptr_t)v;
#endif

    vx_mutex_lock(&tls.lock);
    unsigned at = 0;
    while (at < THREADS_MAX && tls.threads[at])
        at++;
    bool made = at < THREADS_MAX;
    for (unsigned slot = 0; made && slot < IMAGES_MAX; slot++) {
        if (tls.opened[slot].size && !(v[slot] = block_new(slot)))
            made = false;
    }
    if (made) {
        tls.threads[at] = (uintptr_t)pointer;
    } else {
        for (unsigned slot = 0; slot < IMAGES_MAX; slot++)
            block_free((uintptr_t)pointer, slot);
    }
    vx_mutex_unlock(&tls.lock);
    *out = (uintptr_t)pointer;
    return made;
}

void tls_drop(uint64_t pointer)
{
    vx_mutex_lock(&tls.lock);
    for (unsigned i = 0; i < THREADS_MAX; i++) {
        if (tls.threads[i] != pointer)
            continue;
        for (unsigned slot = 0; slot < IMAGES_MAX; slot++)
            block_free(pointer, slot);
        tls.threads[i] = 0;
    }
    vx_mutex_unlock(&tls.lock);
}

static void take_back(unsigned slot)
{
    for (unsigned i = 0; i < THREADS_MAX; i++) {
        if (tls.threads[i])
            block_free(tls.threads[i], slot);
    }
    tls.opened[slot].size = 0;
}

bool tls_add(struct handle self, unsigned slot, const struct image *image)
{
    const struct elf_tls *t = &image->elf.tls;
    if (!t->size)
        return true;
    tls.self = self;
    vx_mutex_lock(&tls.lock);
    tls.opened[slot].init = (const uint8_t *)(uintptr_t)(image->base + t->offset);
    tls.opened[slot].file_size = t->file_size;
    tls.opened[slot].size = t->size;
    bool made = true;
    // A thread sees its new entry when it first learns of the library, which is
    // after the dlopen that made it returns.
    for (unsigned i = 0; made && i < THREADS_MAX; i++) {
        if (tls.threads[i] && !(vector(tls.threads[i])[slot] = block_new(slot)))
            made = false;
    }
    if (!made)
        take_back(slot);
    vx_mutex_unlock(&tls.lock);
    return made;
}

void tls_remove(unsigned slot)
{
    vx_mutex_lock(&tls.lock);
    if (tls.opened[slot].size)
        take_back(slot);
    vx_mutex_unlock(&tls.lock);
}
