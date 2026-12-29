// SPDX-License-Identifier: BSD-2-Clause
// Threads and static thread-local storage. A thread has one mapping at the top
// of a slot of address space: its stack and, above it, its TLS block. The rest
// of the slot, below, stays unmapped and catches an overflow.
#include <rt/panic.h>
#include <rt/string.h>
#include <stdatomic.h>
#include "internal.h"

#define SLOTS_AT UINT64_C(0x2000000000)
#define SLOT_SIZE (UINT64_C(16) << 20)
enum { SLOTS = 256, STACK_DEFAULT = 64 * 1024, STACK_LIMIT = 8 << 20 };

static struct {
    const void *image;
    size_t file_size, size, align;
} tls;

static _Atomic uint64_t slots[SLOTS / 64];

static size_t round_up(size_t n, size_t to)
{
    return (n + to - 1) / to * to;
}

// What the thread pointer's block is aligned to: the segment's alignment, and
// 16 for what lies at the pointer.
static size_t block_align(void)
{
    if (urt_ld) {
        size_t align;
        urt_ld->tls_size(&align);
        return align;
    }
    return tls.align > 16 ? tls.align : 16;
}

// Bytes before the pointer and after it. The linker fixes where the data is
// from the pointer, by the segment's own alignment (the arch's ABI): arm64 has
// a 16-byte control block at the pointer with the data above; amd64 has the
// data below the pointer, which points at itself.
static size_t tls_below(void)
{
#if defined(__aarch64__)
    return 0;
#else
    return round_up(round_up(tls.size, tls.align), block_align());
#endif
}

static size_t tls_bytes(void)
{
    if (urt_ld) {
        size_t align;
        return urt_ld->tls_size(&align);
    }
#if defined(__aarch64__)
    return round_up(16, tls.align) + round_up(tls.size, tls.align);
#else
    return tls_below() + 16;
#endif
}

// Sets up a zeroed block aligned to block_align() and returns the thread
// pointer, or 0 if there is no memory.
static uint64_t tls_make(char *block)
{
    if (urt_ld) {
        uint64_t made;
        return urt_ld->tls_make(block, &made) ? made : 0;
    }
    char *pointer = block + tls_below();
#if defined(__aarch64__)
    memcpy(pointer + round_up(16, tls.align), tls.image, tls.file_size);
#else
    memcpy(pointer - round_up(tls.size, tls.align), tls.image, tls.file_size);
    *(uint64_t *)(void *)pointer = (uintptr_t)pointer;
#endif
    return (uintptr_t)pointer;
}

bool urt_threads_init(const struct vx_startup *start)
{
    tls.image = (const void *)(uintptr_t)start->tls_address;
    tls.file_size = start->tls_file_size;
    tls.size = start->tls_size;
    tls.align = start->tls_align ? start->tls_align : 1;
    if (tls.align > PAGE)
        return false;
    char *block = vx_alloc(tls_bytes() + block_align());
    if (!block)
        return false;
    block = (char *)round_up((uintptr_t)block, block_align());
    return vx_thread_set_tls(tls_make(block)) == VX_OK;
}

static unsigned slot_take(void)
{
    for (unsigned i = 0; i < SLOTS; i++) {
        uint64_t bit = UINT64_C(1) << i % 64;
        if (!(atomic_fetch_or(&slots[i / 64], bit) & bit))
            return i;
    }
    return SLOTS;
}

static void slot_give(unsigned i)
{
    atomic_fetch_and(&slots[i / 64], ~(UINT64_C(1) << i % 64));
}

struct begin {
    int (*run)(void *);
    void *arg;
};

#if defined(__x86_64__)
[[gnu::force_align_arg_pointer]]
#endif
[[noreturn]] static void trampoline(const struct begin *begin)
{
    int code = begin->run(begin->arg);
    vx_thread_exit((uint64_t)(int64_t)code, nullptr);
}

enum vx_status vx_thread_spawn(struct vx_thread *t, int (*run)(void *), void *arg,
                               const struct vx_thread_options *options)
{
    uint32_t priority = options && options->priority ? options->priority : THREAD_PRIORITY;
    size_t stack = options && options->stack_size ? options->stack_size : STACK_DEFAULT;
    *t = (struct vx_thread){};
    if (stack > STACK_LIMIT)
        return VX_LIMIT;
    stack = round_up(stack, PAGE);
    size_t size = stack + round_up(tls_bytes(), PAGE);
    if (size >= SLOT_SIZE)
        return VX_LIMIT;
    unsigned slot = slot_take();
    if (slot == SLOTS)
        return VX_LIMIT;

    struct handle memory, sched = {};
    uint64_t at = SLOTS_AT + (slot + 1) * SLOT_SIZE - size, got;
    enum vx_status status = vx_mem_create(size / PAGE, 0, 0, &memory);
    if (status != VX_OK)
        goto give_slot;
    status = vx_map(vx_self(), memory, 0, size, at, VX_MAP_READ | VX_MAP_WRITE, &got);
    vx_close(&memory);
    if (status != VX_OK)
        goto give_slot;

    // What the thread starts with lies at the top of its stack.
    uint64_t top = at + stack - round_up(sizeof(struct begin), 16);
    struct begin *begin = (struct begin *)(uintptr_t)top;
    *begin = (struct begin){run, arg};
    uint64_t pointer = tls_make((char *)(uintptr_t)(at + stack));

    status = pointer ? vx_waitset_create(&t->exited) : VX_BUDGET;
    if (status == VX_OK)
        status = vx_sched_create(VX_SCHED_TIMESHARE, priority, 2000, 0, 0, &sched);
    if (status == VX_OK)
        status = vx_thread_create(vx_self(), sched, (uintptr_t)trampoline, top, top, pointer,
                                  &t->handle, &t->id);
    if (status == VX_OK)
        status = vx_waitset_watch(t->exited, t->handle, 1, 0, 0);
    if (status == VX_OK)
        status = vx_thread_start(t->handle);
    if (sched.value)
        vx_close(&sched); // the thread holds it
    if (status == VX_OK) {
        t->slot = slot;
        t->size = size;
        t->tls = pointer;
        return VX_OK;
    }
    if (t->handle.value)
        vx_close(&t->handle);
    if (t->exited.value)
        vx_close(&t->exited);
    if (urt_ld && pointer)
        urt_ld->tls_drop(pointer);
    vx_unmap(vx_self(), at, size);
give_slot:
    slot_give(slot);
    return status;
}

int vx_thread_join(struct vx_thread *t)
{
    struct vx_event event;
    uint64_t count = 0;
    enum vx_status status;
    // A cancel meant for the joiner does not end a join.
    while ((status = vx_waitset_wait(t->exited, &event, 1, 0, 0, &count)) == VX_CANCELED) {
    }
    struct vx_thread_status s;
    if (status == VX_OK)
        status = vx_thread_info(t->handle, &s);
    if (status != VX_OK)
        panic("join: answered %u", status);
    vx_close(&t->exited);
    vx_close(&t->handle);
    if (urt_ld)
        urt_ld->tls_drop(t->tls);
    vx_unmap(vx_self(), SLOTS_AT + (t->slot + 1) * SLOT_SIZE - t->size, t->size);
    slot_give(t->slot);
    return (int)s.code;
}

uint64_t vx_thread_id(void)
{
    static _Thread_local uint64_t id;
    if (!id)
        id = vx_thread_self();
    return id;
}
