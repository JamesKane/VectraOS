// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/lock.h>
#include <kbase/frame.h>
#include <kernel/cpu.h>
#include <kernel/kmap.h>
#include <kernel/machine.h>

#define BLOCK (UINT64_C(2) << 20)
#define ENTRIES 512
// Stacks, above the region, each with an unmapped page below it.
#define STACKS_AT (UINT64_C(1) << 30)

extern const char __image_start[], __text_end[], __data_start[], __image_end[];

static uint64_t root, stacks;

static unsigned index_at(uint64_t va, unsigned level)
{
    return va >> (12 + 9 * (machine_pt_levels() - 1 - level)) & (ENTRIES - 1);
}

// Maps [va, va + size), in blocks where the addresses and size allow.
static bool map(uint64_t va, uint64_t pa, uint64_t size, unsigned access, enum pt_type type)
{
    while (size) {
        bool block = !((va | pa) % BLOCK) && size >= BLOCK;
        unsigned depth = machine_pt_levels() - (block ? 2 : 1);
        uint64_t *table = machine_phys(root);
        for (unsigned level = 0; level < depth; level++) {
            uint64_t *slot = &table[index_at(va, level)];
            if (!machine_pte_present(*slot)) {
                uint64_t below = frame_alloc(0);
                if (!below)
                    return false;
                machine_pt_commit(); // the zeroes before the link
                *slot = machine_pte_table(below);
            }
            table = machine_phys(machine_pte_address(*slot));
        }
        table[index_at(va, depth)] = machine_kernel_leaf(pa, access, type, block);
        uint64_t step = block ? BLOCK : PAGE_SIZE;
        va += step;
        pa += step;
        size -= step;
    }
    return true;
}

// The part of [from, to) inside [low, high), in the direct map.
static bool direct(uint64_t from, uint64_t to, uint64_t low, uint64_t high, unsigned access)
{
    if (from < low)
        from = low;
    if (to > high)
        to = high;
    return from >= to || map(machine_direct_base() + from, from, to - from, access, PT_NORMAL);
}

static bool map_device(uint64_t pa, uint64_t size)
{
    return !size || map(machine_direct_base() + pa, pa, size, PT_READ | PT_WRITE, PT_DEVICE);
}

// Outermost: mapping may need a frame for a table, under the frames' own lock.
static struct lock device_lock = LOCK_INIT(RANK_LINES);

// A window of its own for device pages, above the stacks and under the same
// top-level entry, which every root made later shares. The direct map is not
// used: arm64's is too short for a board's high devices, and has the kernel's
// own addresses in it.
#define DEVICES_AT (UINT64_C(1) << 29) // above the stacks
#define DEVICE_PAGES 1024              // 128 quiesce sets of 8 operations

static uint64_t device_pa[DEVICE_PAGES];
static unsigned device_count;

void *machine_device_page(uint64_t pa)
{
    LOCKED(&device_lock);
    uint64_t at = stacks + DEVICES_AT;
    unsigned n = 0;
    while (n < device_count && device_pa[n] != pa)
        n++;
    if (n == device_count) {
        if (n == DEVICE_PAGES ||
            !map(at + n * (uint64_t)PAGE_SIZE, pa, PAGE_SIZE, PT_READ | PT_WRITE, PT_DEVICE))
            return nullptr;
        machine_pt_commit();
        device_pa[n] = pa;
        device_count++;
    }
    return (void *)(uintptr_t)(at + n * (uint64_t)PAGE_SIZE);
}

bool kmap_device(uint64_t pa, uint64_t size)
{
    bool ok = map_device(pa, size);
    machine_pt_commit();
    return ok;
}

bool kmap_init(const struct bootinfo *info, const struct memory_range *ranges)
{
    root = frame_alloc(0);
    if (!root)
        return false;
    uint64_t region = info->kernel_region, image = region + KERNEL_REGION_IMAGE;
    uint64_t base = (uintptr_t)__image_start;
    uint64_t text = (uintptr_t)__text_end - base, constants = (uintptr_t)__data_start - base;
    uint64_t whole = (uintptr_t)__image_end - base;
    const unsigned rw = PT_READ | PT_WRITE;

    for (uint32_t i = 0; i < info->range_count; i++) {
        const struct memory_range *r = &ranges[i];
        if (r->kind != MEMORY_FREE && r->kind != MEMORY_KERNEL && r->kind != MEMORY_BOOTFS &&
            r->kind != MEMORY_ACPI_RECLAIM && r->kind != MEMORY_ACPI_NVS &&
            r->kind != MEMORY_KEPT)
            continue;
        uint64_t from = (r->base + PAGE_SIZE - 1) & ~(uint64_t)(PAGE_SIZE - 1);
        uint64_t to = (r->base + r->size) & ~(uint64_t)(PAGE_SIZE - 1);
        if (!direct(from, to, 0, image, rw) ||
            !direct(from, to, image, image + constants, PT_READ) ||
            !direct(from, to, image + constants, UINT64_MAX, rw))
            return false;
    }

    // The region at its link address: the image by its parts, the rest data.
    uint64_t at = base - KERNEL_REGION_IMAGE;
    if (!map(at, region, KERNEL_REGION_IMAGE, rw, PT_NORMAL) ||
        !map(base, image, text, PT_READ | PT_EXEC, PT_NORMAL) ||
        !map(base + text, image + text, constants - text, PT_READ, PT_NORMAL) ||
        !map(base + constants, image + constants, whole - constants, rw, PT_NORMAL) ||
        !map(base + whole, image + whole, KERNEL_REGION_SIZE - KERNEL_REGION_IMAGE - whole, rw,
             PT_NORMAL))
        return false;

    if (info->console.kind == CONSOLE_PL011 || info->console.kind == CONSOLE_16550_MMIO) {
        uint64_t page = info->console.base & ~(uint64_t)(PAGE_SIZE - 1);
        if (!map(machine_direct_base() + page, page, PAGE_SIZE, rw, PT_DEVICE))
            return false;
    }
    stacks = at + STACKS_AT;
    if (!machine_map_devices(info, map_device))
        return false;
    machine_kernel_tables(root);
    return true;
}

static bool walk(const struct bootinfo *info, uint64_t table, unsigned level)
{
    const uint64_t *e = machine_phys(table);
    uint64_t image = info->kernel_region + KERNEL_REGION_IMAGE;
    uint64_t guarded = image + ((uintptr_t)__data_start - (uintptr_t)__image_start);
    for (unsigned i = 0; i < ENTRIES; i++) {
        if (!machine_pte_present(e[i]))
            continue;
        bool last = level + 1 == machine_pt_levels();
        if (!last && !machine_pte_is_block(e[i])) {
            if (!walk(info, machine_pte_address(e[i]), level + 1))
                return false;
            continue;
        }
        unsigned access = machine_pte_access(e[i]);
        uint64_t pa = machine_pte_address(e[i]), size = last ? PAGE_SIZE : BLOCK;
        if (access & PT_WRITE && access & PT_EXEC)
            return false;
        // Nothing of the kernel's is the program's (F-kernel-22).
        if (machine_pte_user_reachable(e[i]))
            return false;
        if (access & PT_WRITE && pa < guarded && pa + size > image)
            return false;
    }
    return true;
}

bool kmap_check(const struct bootinfo *info)
{
    return walk(info, root, 0);
}

uint64_t kmap_stack_top(unsigned core)
{
    return stacks + (core + 1) * (uint64_t)(KERNEL_STACK_PAGES + 1) * PAGE_SIZE;
}

uint64_t kmap_stack(unsigned core)
{
    uint64_t top = kmap_stack_top(core), at = top - KERNEL_STACK_PAGES * (uint64_t)PAGE_SIZE;
    for (unsigned i = 0; i < KERNEL_STACK_PAGES; i++) {
        uint64_t pa = frame_alloc(0);
        if (!pa || !map(at + i * (uint64_t)PAGE_SIZE, pa, PAGE_SIZE, PT_READ | PT_WRITE, PT_NORMAL))
            return 0;
    }
    machine_pt_commit();
    return top;
}
