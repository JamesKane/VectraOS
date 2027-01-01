// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <bootimg/bootimg.h>
#include <elf/elf.h>
#include <kbase/frame.h>
#include <kbase/klogring.h>
#include <kbase/machine.h>
#include <kbase/sched.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <kernel/panic.h>
#include <kernel/userboot.h>
#include <rt/string.h>

#define IMAGE_AT VX_USERBOOT_IMAGE
#define START_AT VX_USERBOOT_START
#define STACK_AT UINT64_C(0x30000000)
#define STACK_PAGES 4

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#else
#define MACHINE ELF_AMD64
#endif

// An eager memory holding a copy of `size` bytes.
static struct memory *copy_of(struct domain *d, const void *bytes, size_t size, uint32_t flags)
{
    uint64_t pages = size ? (size + PAGE_SIZE - 1) / PAGE_SIZE : 1, next = 0;
    struct memory *m;
    if (memory_new(d->account, pages, VX_MEM_EAGER | flags, 0, &m) != VX_OK)
        return nullptr;
    bool done = false;
    while (!done) {
        if (memory_fill(m, &next, 64, &done) != VX_OK)
            return nullptr;
    }
    for (uint64_t n = 0; n * PAGE_SIZE < size; n++) {
        uint64_t pa;
        LOCKED(&m->lock);
        if (memory_page(m, n, false, &pa) != VX_OK || !pa)
            return nullptr;
        size_t left = size - n * PAGE_SIZE;
        memcpy(machine_phys(pa), (const uint8_t *)bytes + n * PAGE_SIZE,
               left < PAGE_SIZE ? left : PAGE_SIZE);
    }
    return m;
}

static bool map_at(struct domain *d, struct memory *m, uint64_t at, unsigned access)
{
    uint64_t va;
    return m && space_map(&d->space, m, 0, m->pages, at, access, access, &va) == VX_OK;
}

// Loads the program: relocated into one run of frames, then each segment into
// memory of its own with its own access.
static uint64_t load(struct domain *d, const struct bootimg_entry *file)
{
    struct elf elf;
    if (elf_open(&elf, file->data, file->size, MACHINE, PAGE_SIZE << FRAME_ORDER_MAX) != ELF_OK)
        return 0;
    unsigned order = 0;
    while ((PAGE_SIZE << order) < elf.memory_size)
        order++;
    uint64_t run = frame_alloc(order);
    if (!run || elf_load(&elf, machine_phys(run), IMAGE_AT) != ELF_OK)
        return 0;
    struct elf_segment s;
    for (unsigned i = 0; elf_segment(&elf, i, &s); i++) {
        struct memory *m = copy_of(d, (const uint8_t *)machine_phys(run) + s.offset, s.size,
                                   s.execute ? VX_MEM_EXEC : 0);
        unsigned access =
            VX_MAP_READ | (s.write ? VX_MAP_WRITE : 0) | (s.execute ? VX_MAP_EXEC : 0);
        if (!map_at(d, m, IMAGE_AT + s.offset, access))
            return 0;
        object_drop(&m->object); // the mapping holds it
    }
    frame_free(run, order);
    return IMAGE_AT + elf.entry;
}

// Installs a handle that takes over the caller's ref; 0 on failure.
static uint64_t give(struct domain *d, struct object *o, uint32_t rights)
{
    uint64_t value = 0;
    return o && handle_install(&d->handles, o, rights, &value) == VX_OK ? value : 0;
}

static uint64_t give_copy(struct domain *d, const void *bytes, size_t size)
{
    struct memory *m = copy_of(d, bytes, size, 0);
    return give(d, m ? &m->object : nullptr, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ);
}

bool userboot_start(const struct bootinfo *info, struct domain *first, bool panic_record)
{
    struct bootimg_entry file;
    if (!bootimg_find(machine_phys(info->bootfs.address), info->bootfs.size, "userboot", &file)) {
        klog("vectra: no userboot in the boot image\n");
        return false;
    }
    uint64_t entry = load(first, &file);
    struct memory *stack, *start_page;
    if (!entry || memory_new(first->account, STACK_PAGES, 0, 0, &stack) != VX_OK ||
        !map_at(first, stack, STACK_AT, VX_MAP_READ | VX_MAP_WRITE))
        return false;
    object_drop(&stack->object);

    struct vx_boot_facts facts = {.slot = info->slot,
                                  .trial = info->trial,
                                  .warm_boots = info->warm_boots,
                                  .console_kind = info->console.kind == CONSOLE_PL011 ? 1 : 2,
                                  .console_base = info->console.base,
                                  .watchdog = machine_watchdog_present()};
    memcpy(facts.boot_partition, info->boot_partition, 16);

    if (!object_hold(&first->object))
        return false;
    struct memory *log = log_memory();
    struct vx_start start = {
        .self_domain = give(first, &first->object,
                            VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL |
                                VX_R_DOMAIN_MAP | VX_R_DOMAIN_SPAWN),
        .boot_image = give_copy(first, machine_phys(info->bootfs.address), info->bootfs.size),
        .log = give(first, log ? &log->object : nullptr,
                    VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ),
        .command_line =
            give_copy(first, machine_phys(info->command_line.address), info->command_line.size),
        .node_files =
            give_copy(first, machine_phys(info->node_files.address), info->node_files.size),
        .boot_facts = give_copy(first, &facts, sizeof facts),
    };
    // The copy is userboot's: the pack, which holds the node key, goes (M05-1
    // §2).
    memset(machine_phys(info->node_files.address), 0, info->node_files.size);
    if (!start.self_domain || !start.boot_image || !start.log)
        return false;
    if (panic_record) {
        struct memory *record;
        if (memory_fixed(first->account, panic_range(info), KERNEL_REGION_PANIC_SIZE / PAGE_SIZE,
                         &record) != VX_OK)
            return false;
        start.panic_record =
            give(first, &record->object,
                 VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE);
    }
    start_page = copy_of(first, &start, sizeof start, 0);
    if (!map_at(first, start_page, START_AT, VX_MAP_READ))
        return false;
    object_drop(&start_page->object);

    struct sched *s;
    struct thread *t;
    if (sched_new(first->account, VX_SCHED_TIMESHARE, 5, 2000, 0, 0, &s) != VX_OK ||
        thread_new(first, s, entry, STACK_AT + STACK_PAGES * (uint64_t)PAGE_SIZE, START_AT, 0,
                   &t) != VX_OK)
        return false;
    object_drop(&s->object);
    bool started = sched_start(t);
    object_drop(&t->object);
    return started;
}
