// SPDX-License-Identifier: BSD-2-Clause
// Warm boot (platform §4.4, kernel §4.5). Everything that can fail happens
// first, with the system running: the next kernel, its images and its BootInfo
// are staged in free frames, charged to the caller, and a refusal gives every
// frame back. Only then are the cores stopped and the jump made (panic_warm).
#include <abi/abi.h>
#include <bootimg/bootimg.h>
#include <elf/elf.h>
#include <handoff/warm.h>
#include <kbase/account.h>
#include <kbase/domain.h>
#include <kbase/frame.h>
#include <kbase/iommu.h>
#include <kbase/machine.h>
#include <kbase/random.h>
#include <kbase/space.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <kernel/panic.h>
#include <kernel/warm.h>
#include <rt/inttypes.h>
#include <rt/string.h>
#include <stdatomic.h>

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#define KERNEL_VIRTUAL KERNEL_BASE_ARM64
#else
#define MACHINE ELF_AMD64
#define KERNEL_VIRTUAL KERNEL_BASE_AMD64
#endif

#define RANGES_MAX ((KERNEL_REGION_IMAGE - KERNEL_REGION_RANGES) / sizeof(struct memory_range))
#define KEPT_MAX 258 // every core's table and the shared one

// The next kernel's note, which the kernel now running looks for.
[[gnu::used, gnu::retain, gnu::section(".note.vectra.bootinfo"), gnu::aligned(4)]]
static const struct bootinfo_note note = BOOTINFO_NOTE(VX_BOOT_STAMP);

static const struct bootinfo *boot;
static atomic_flag busy = ATOMIC_FLAG_INIT; // one warm boot at a time
static struct boot_span kept[KEPT_MAX];
static struct warm_jump jump;

void warm_init(const struct bootinfo *info)
{
    boot = info;
}

// A run of frames holding staged bytes, charged to the caller.
struct staged {
    uint64_t pa, pages, size;
};

static uint32_t stage_new(struct domain *d, struct staged *s, uint64_t size)
{
    *s = (struct staged){.pages = (size + PAGE_SIZE - 1) / PAGE_SIZE, .size = size};
    if (!size)
        return VX_OK;
    uint32_t status = account_charge(d->account, s->pages * PAGE_SIZE);
    if (status != VX_OK)
        return status;
    s->pa = frame_alloc_run(s->pages);
    if (!s->pa) {
        account_uncharge(d->account, s->pages * PAGE_SIZE);
        return VX_NO_MEMORY;
    }
    return VX_OK;
}

static uint32_t stage_copy(struct domain *d, struct staged *s, uint64_t va, uint64_t size)
{
    uint32_t status = stage_new(d, s, size);
    if (status == VX_OK && size)
        status = space_copy_in(&d->space, machine_phys(s->pa), va, (size_t)size);
    return status;
}

static void stage_free(struct domain *d, struct staged *s)
{
    if (!s->pa)
        return;
    // The node files hold the node key: nothing of them is left behind.
    memset(machine_phys(s->pa), 0, (size_t)(s->pages * PAGE_SIZE));
    for (uint64_t i = 0; i < s->pages; i++)
        frame_free(s->pa + i * PAGE_SIZE, 0);
    account_uncharge(d->account, s->pages * PAGE_SIZE);
    s->pa = 0;
}

struct staging {
    struct staged file, image, bootfs, line, node;
    struct elf elf;
};

// The kernel, laid out as the region will be: its image at KERNEL_REGION_IMAGE,
// BootInfo and the ranges below.
static uint32_t load_kernel(struct domain *d, struct staging *s, const struct vx_warm_boot *req)
{
    uint32_t status = stage_copy(d, &s->file, req->kernel, req->kernel_length);
    if (status != VX_OK)
        return status;
    enum elf_error e = elf_open(&s->elf, machine_phys(s->file.pa), (size_t)s->file.size, MACHINE,
                                KERNEL_REGION_SIZE - KERNEL_REGION_IMAGE - (UINT64_C(1) << 20));
    if (e != ELF_OK) {
        klog("vectra: warm boot: the kernel is refused: %s\n", elf_error_text(e));
        return VX_INVALID;
    }
    status = stage_new(d, &s->image, KERNEL_REGION_IMAGE + s->elf.memory_size);
    if (status != VX_OK)
        return status;
    uint8_t *image = (uint8_t *)machine_phys(s->image.pa) + KERNEL_REGION_IMAGE;
    e = elf_load(&s->elf, image, KERNEL_VIRTUAL + KERNEL_REGION_IMAGE);
    if (e != ELF_OK) {
        klog("vectra: warm boot: the kernel is refused: %s\n", elf_error_text(e));
        return VX_INVALID;
    }
    stage_free(d, &s->file);
    // A kernel that would not take this build's BootInfo stops at once: better
    // refused while this one still runs (platform §4.4).
    if (!bootinfo_noted(image, (size_t)s->elf.memory_size, VX_BOOT_STAMP)) {
        klog("vectra: warm boot: the kernel takes another BootInfo\n");
        return VX_UNSUPPORTED;
    }
    return VX_OK;
}

static uint32_t load_files(struct domain *d, struct staging *s, const struct vx_warm_boot *req)
{
    uint32_t status = stage_copy(d, &s->bootfs, req->image, req->image_length);
    if (status != VX_OK)
        return status;
    struct bootimg_entry first;
    if (!bootimg_find(machine_phys(s->bootfs.pa), (size_t)s->bootfs.size, "userboot", &first)) {
        klog("vectra: warm boot: no userboot in the boot image\n");
        return VX_INVALID;
    }
    // A page of its own, NUL-terminated, as the boot stage gives it.
    status = stage_new(d, &s->line, PAGE_SIZE);
    if (status != VX_OK)
        return status;
    char *line = machine_phys(s->line.pa);
    size_t length = (size_t)req->command_line_length;
    if (length) {
        status = space_copy_in(&d->space, line, req->command_line, length);
        if (status != VX_OK)
            return status;
    } else {
        length = (size_t)boot->command_line.size;
        memcpy(line, machine_phys(boot->command_line.address), length);
    }
    while (length && (uint8_t)line[length - 1] <= ' ')
        line[--length] = '\0';
    if (strnlen(line, length) != length)
        return VX_INVALID;
    s->line.size = length;
    return stage_copy(d, &s->node, req->node_files, req->node_files_length);
}

// The next boot's BootInfo, written into the staged image. The memory map is
// this one's with the old kernel and images given back and the new ones taken.
static uint32_t describe(struct staging *s)
{
    uint8_t *region = machine_phys(s->image.pa);
    struct bootinfo *info = (struct bootinfo *)(region + KERNEL_REGION_BOOTINFO);
    *info = *boot;
    info->kernel_image_size = s->elf.memory_size;
    info->bootfs = (struct boot_span){s->bootfs.pa, s->bootfs.size};
    info->command_line = (struct boot_span){s->line.pa, s->line.size};
    info->node_files = (struct boot_span){s->node.pa, s->node.size};
    info->warm_boots = boot->warm_boots + 1;
    random_read(info->entropy, sizeof info->entropy);
    info->entropy_bytes = sizeof info->entropy;

    size_t n = machine_warm_kept(kept, KEPT_MAX);
    if (n > KEPT_MAX)
        return VX_LIMIT;
    struct memmap map = {.range = (struct memory_range *)(region + KERNEL_REGION_RANGES),
                         .capacity = RANGES_MAX};
    const struct boot_span images[] = {
        {s->bootfs.pa, s->bootfs.size},
        {s->line.pa, PAGE_SIZE},
        {s->node.pa, s->node.size},
    };
    warm_map(&map, machine_phys(boot->ranges), boot->range_count, boot->kernel_region, images,
             sizeof images / sizeof *images, kept, n);
    if (map.overflow)
        return VX_LIMIT;
    info->ranges = boot->kernel_region + KERNEL_REGION_RANGES;
    info->range_count = map.count;
    // The next kernel reads what it is given with its caches off.
    machine_clean(machine_phys(s->bootfs.pa), (size_t)s->bootfs.size);
    machine_clean(machine_phys(s->line.pa), PAGE_SIZE);
    if (s->node.size)
        machine_clean(machine_phys(s->node.pa), (size_t)s->node.size);
    return VX_OK;
}

static uint32_t stage(struct domain *d, struct staging *s, const struct vx_warm_boot *req)
{
    uint32_t status = load_kernel(d, s, req);
    if (status == VX_OK)
        status = load_files(d, s, req);
    if (status == VX_OK)
        status = describe(s);
    if (status != VX_OK)
        return status;
    jump = (struct warm_jump){.from = s->image.pa,
                              .length = s->image.pages * PAGE_SIZE,
                              .region = boot->kernel_region,
                              .entry = boot->kernel_region + KERNEL_REGION_IMAGE + s->elf.entry,
                              .info = boot->kernel_region + KERNEL_REGION_BOOTINFO};
    return machine_warm_prepare(&jump, boot) ? VX_OK : VX_NO_MEMORY;
}

uint32_t machine_warm_boot(struct domain *d, const struct vx_warm_boot *req)
{
    if (req->flags & ~(uint64_t)VX_WARM_CHECK || !req->kernel_length ||
        req->kernel_length > VX_WARM_KERNEL_MAX || !req->image_length ||
        req->image_length > VX_WARM_IMAGE_MAX || req->command_line_length > VX_WARM_LINE_MAX ||
        req->node_files_length > VX_WARM_NODE_MAX)
        return VX_INVALID;
    if (atomic_flag_test_and_set(&busy))
        return VX_BUSY;
    static struct staging s;
    memset(&s, 0, sizeof s);
    uint32_t status = stage(d, &s, req);
    bool prepared = status == VX_OK;
    if (status == VX_OK && !(req->flags & VX_WARM_CHECK)) {
        // Nothing can reach memory past here, or the answer is Busy (M04-2 §4.8).
        status = iommu_warm_begin();
        if (status == VX_OK) {
            klog("vectra: warm boot %u: stopping\n", boot->warm_boots + 1);
            panic_warm(&jump);
        }
    }
    if (prepared)
        machine_warm_release(&jump);
    stage_free(d, &s.file);
    stage_free(d, &s.image);
    stage_free(d, &s.bootfs);
    stage_free(d, &s.line);
    stage_free(d, &s.node);
    atomic_flag_clear(&busy);
    return status;
}
