// SPDX-License-Identifier: BSD-2-Clause
// The loader (platform §4.1): small, rarely replaced. It knows the slot record,
// the manifest and the handover, and nothing of ACPI, ELF or BootInfo.
#include <efi/efi.h>
#include <handoff/handover.h>
#include <rt/format.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <slot/slot.h>
#include <stdarg.h>

#if defined(__aarch64__)
#define ARCH MANIFEST_ARM64
#else
#define ARCH MANIFEST_AMD64
#endif

#define PAGE 4096
#define FILE_MAX (UINT64_C(96) << 20)

static struct efi_system_table *st;
static struct efi_boot_services *bs;
static struct efi_file *root;

// ---- messages ----

static void out(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    char16 wide[128];
    size_t at = 0;
    for (size_t i = 0; i < n; i++) {
        if (at > 124) {
            wide[at] = 0;
            st->console_out->output_string(st->console_out, wide);
            at = 0;
        }
        if (text[i] == '\n')
            wide[at++] = '\r';
        wide[at++] = (uint8_t)text[i];
    }
    wide[at] = 0;
    st->console_out->output_string(st->console_out, wide);
}

[[gnu::format(printf, 1, 2)]] static void say(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    out(nullptr, "loader: ", 8);
    vx_format(out, nullptr, fmt, ap);
    out(nullptr, "\n", 1);
    va_end(ap);
}

void panic_write(const char *text, size_t n)
{
    out(nullptr, text, n);
}

void panic_halt(void)
{
    for (;;) {
    }
}

// ---- files ----

static void widen(char16 *to, const char *from, size_t cap)
{
    size_t i = 0;
    for (; from[i] && i + 1 < cap; i++)
        to[i] = (uint8_t)from[i];
    to[i] = 0;
}

static struct efi_file *open_path(const char *path, uint64_t mode)
{
    char16 wide[128];
    widen(wide, path, 128);
    struct efi_file *file;
    return root->open(root, &file, wide, mode, 0) ? nullptr : file;
}

// Reads at most cap bytes and returns how many there were, 0 on an error. A file
// of a fixed size is longer than what it holds (M05-3 §3.6): nothing past cap is
// looked at.
static size_t read_some(struct efi_file *file, void *buffer, size_t cap)
{
    size_t total = 0;
    while (total < cap) {
        size_t n = cap - total;
        if (file->read(file, &n, (uint8_t *)buffer + total))
            return 0;
        if (!n)
            break;
        total += n;
    }
    return total;
}

static size_t read_path(const char *path, void *buffer, size_t cap)
{
    struct efi_file *file = open_path(path, EFI_FILE_READ);
    if (!file)
        return 0;
    size_t n = read_some(file, buffer, cap);
    file->close(file);
    return n;
}

// Page buffers come from as high as firmware will give them, so that they are
// not where the kernel's placement rule looks first.
static void *allocate(uint64_t size)
{
    uint64_t at = UINT64_C(0xFFFFFFFFFF);
    if (bs->allocate_pages(EFI_ALLOCATE_MAX, EFI_LOADER_DATA, (size + PAGE - 1) / PAGE, &at))
        return nullptr;
    return (void *)at;
}

static void release(void *at, uint64_t size)
{
    if (at)
        bs->free_pages((uint64_t)at, (size + PAGE - 1) / PAGE);
}

// ---- the record ----

// The disk the loader was started from, and the blocks of the record's two
// copies on it. Null if there is no record partition: then there is no record.
static struct efi_block_io *disk;
static uint64_t record_block[2];
static struct slot_record record;
static unsigned older; // the copy to write next

static bool read_blocks(uint64_t lba, void *buffer, size_t bytes)
{
    return !disk->read_blocks(disk, disk->media->media_id, lba, bytes, buffer);
}

// The whole disk under a GPT partition, and the partition's first block: the
// device path up to the partition's node, and that node.
static struct efi_block_io *disk_of(efi_handle device, uint64_t *start)
{
    static const struct efi_guid path_guid = EFI_DEVICE_PATH_GUID, block_guid = EFI_BLOCK_IO_GUID;
    const uint8_t *path;
    if (bs->handle_protocol(device, &path_guid, (void **)&path))
        return nullptr;
    static uint8_t parent[512];
    size_t length = 0;
    for (;;) {
        const uint8_t *node = path + length;
        unsigned n = node[2] | node[3] << 8;
        if (node[0] == 0x7F || n < 4 || length + n + 4 > sizeof parent)
            return nullptr;
        if (node[0] == 4 && node[1] == 1) // media, hard drive
            break;
        length += n;
    }
    const uint8_t *partition = path + length;
    if ((partition[2] | partition[3] << 8) < 42 || partition[40] != 2) // not GPT
        return nullptr;
    memcpy(start, partition + 8, sizeof *start);
    memcpy(parent, path, length);
    static const uint8_t end[4] = {0x7F, 0xFF, 4, 0};
    memcpy(parent + length, end, sizeof end);
    const void *rest = parent;
    efi_handle handle;
    struct efi_block_io *io;
    if (bs->locate_device_path(&block_guid, &rest, &handle) || ((const uint8_t *)rest)[0] != 0x7F ||
        bs->handle_protocol(handle, &block_guid, (void **)&io))
        return nullptr;
    const struct efi_block_media *m = io->media;
    bool usable = m->present && !m->logical_partition && m->block_size >= SLOT_SECTOR &&
                  m->block_size <= PAGE && !(m->block_size & (m->block_size - 1)) &&
                  m->io_align <= PAGE;
    return usable ? io : nullptr;
}

// Reads the GPT whose header is at `at` and finds the record partition in it.
static enum slot_gpt_result find_in_gpt(uint64_t at, uint64_t esp, uint8_t *buffer)
{
    uint32_t block = disk->media->block_size;
    struct slot_gpt gpt;
    if (!read_blocks(at, buffer, block) ||
        !slot_gpt_header(buffer, block, at, disk->media->last_block, &gpt))
        return SLOT_GPT_DAMAGED;
    size_t bytes = (size_t)slot_gpt_blocks(&gpt, block) * block;
    if (!read_blocks(gpt.table, buffer, bytes))
        return SLOT_GPT_DAMAGED;
    return slot_gpt_find(&gpt, buffer, block, esp, record_block);
}

static void find_record(efi_handle device)
{
    uint64_t esp;
    disk = disk_of(device, &esp);
    if (!disk)
        return;
    uint8_t *buffer = allocate(SLOT_GPT_TABLE_MAX + PAGE);
    // The second header, at the end of the disk, is only for a damaged first
    // one: after a disk is written over, it may describe what was there before.
    enum slot_gpt_result found = buffer ? find_in_gpt(1, esp, buffer) : SLOT_GPT_NONE;
    if (found == SLOT_GPT_DAMAGED)
        found = find_in_gpt(disk->media->last_block, esp, buffer);
    if (found != SLOT_GPT_FOUND)
        disk = nullptr;
    release(buffer, SLOT_GPT_TABLE_MAX + PAGE);
}

alignas(PAGE) static uint8_t sector[2][PAGE];

static bool read_record(void)
{
    if (!disk) {
        say("no record partition");
        return false;
    }
    size_t n[2];
    for (int i = 0; i < 2; i++)
        n[i] = read_blocks(record_block[i], sector[i], disk->media->block_size) ? SLOT_SECTOR : 0;
    return slot_record_read(sector[0], n[0], sector[1], n[1], &record, &older);
}

// Writes `next` over the older copy and flushes. On success it is the record.
static bool write_record(struct slot_record next)
{
    if (!disk || disk->media->read_only)
        return false;
    next.seq = record.seq + 1;
    memset(sector[0], 0, PAGE);
    slot_record_encode(&next, sector[0]);
    bool ok = !disk->write_blocks(disk, disk->media->media_id, record_block[older],
                                  disk->media->block_size, sector[0]) &&
              !disk->flush_blocks(disk);
    if (ok) {
        record = next;
        older ^= 1;
    }
    return ok;
}

// ---- slots ----

// The manifest is as long as its own size field says, and no longer than what
// was read: manifest_decode holds it to both.
static bool read_manifest(enum slot_id slot, struct manifest *m)
{
    static uint8_t bytes[MANIFEST_SIZE_MAX];
    char path[64];
    vx_snprintf(path, sizeof path, "\\vectra\\%c\\manifest", slot == SLOT_A ? 'a' : 'b');
    size_t n = read_path(path, bytes, sizeof bytes);
    return manifest_decode(bytes, n, m) && m->arch == ARCH;
}

static struct handover handover;
// What each file's pages were asked for: its size may be less, when read short.
static uint64_t allocated[HANDOVER_FILES];

static void forget_files(void)
{
    for (uint32_t i = 0; i < handover.files; i++)
        release((void *)handover.file[i].address, allocated[i] + 1);
    handover.files = 0;
    memset(handover.file, 0, sizeof handover.file);
}

static struct handover_file *add_file(const char *prefix, const char *name, uint64_t size)
{
    if (handover.files == HANDOVER_FILES || size > FILE_MAX)
        return nullptr;
    void *at = allocate(size + 1);
    if (!at)
        return nullptr;
    allocated[handover.files] = size;
    struct handover_file *f = &handover.file[handover.files++];
    vx_snprintf(f->name, sizeof f->name, "%s%s", prefix, name);
    f->address = (uint64_t)at;
    f->size = size;
    return f;
}

// Every file the manifest lists, read and checked. What is checked is what is
// used: the boot stage reads no files.
static bool load_slot(enum slot_id slot, const struct manifest *m)
{
    static const char *const required[] = {"boot.efi", "kernel.elf", "bootfs.img", "cmdline"};
    for (size_t i = 0; i < sizeof required / sizeof *required; i++) {
        if (!manifest_find(m, required[i])) {
            say("slot %c lists no %s", 'a' + slot, required[i]);
            return false;
        }
    }
    for (uint32_t i = 0; i < m->count; i++) {
        const struct manifest_file *want = &m->file[i];
        struct handover_file *f = add_file("", want->name, want->size);
        if (!f)
            return false;
        char path[96];
        vx_snprintf(path, sizeof path, "\\vectra\\%c\\%s", 'a' + slot, want->name);
        // Exactly the manifest's size: a shorter file gives fewer, and fails.
        size_t n = read_path(path, (void *)f->address, want->size);
        if (!manifest_check(want, (void *)f->address, n)) {
            say("slot %c: %s does not match its manifest", 'a' + slot, want->name);
            return false;
        }
    }
    return true;
}

// The node files, whatever they are.
static void load_node(void)
{
    struct efi_file *dir = open_path("\\vectra\\node", EFI_FILE_READ);
    if (!dir)
        return;
    static union {
        struct efi_file_info info;
        uint8_t bytes[600];
    } entry;
    for (int i = 0; i < 64; i++) {
        size_t n = sizeof entry;
        if (dir->read(dir, &n, &entry) || !n)
            break;
        if (entry.info.attribute & EFI_FILE_DIRECTORY)
            continue;
        char name[HANDOVER_NAME - 5];
        size_t k = 0;
        for (; k + 1 < sizeof name && entry.info.name[k] > 0 && entry.info.name[k] < 127; k++)
            name[k] = (char)entry.info.name[k];
        name[k] = '\0';
        if (entry.info.name[k] || entry.info.file_size > (1u << 20))
            continue;
        struct handover_file *f = add_file("node/", name, entry.info.file_size);
        if (!f)
            break;
        char path[96];
        vx_snprintf(path, sizeof path, "\\vectra\\node\\%s", name);
        f->size = read_path(path, (void *)f->address, f->size);
    }
    dir->close(dir);
}

static bool start_stage(efi_handle self)
{
    const struct handover_file *stage = nullptr;
    for (uint32_t i = 0; i < handover.files; i++) {
        if (memcmp(handover.file[i].name, "boot.efi", 9) == 0)
            stage = &handover.file[i];
    }
    efi_handle child;
    if (!stage || bs->load_image(0, self, nullptr, (void *)stage->address, stage->size, &child)) {
        say("the boot stage cannot be loaded");
        return false;
    }
    static const struct efi_guid loaded = EFI_LOADED_IMAGE_GUID;
    struct efi_loaded_image *image;
    if (bs->handle_protocol(child, &loaded, (void **)&image))
        return false;
    image->load_options = &handover;
    image->load_options_size = sizeof handover;
    bs->set_watchdog_timer(60, 0, 0, nullptr);
    efi_status status = bs->start_image(child, nullptr, nullptr);
    bs->set_watchdog_timer(0, 0, 0, nullptr);
    say("the boot stage returned %llx", (unsigned long long)status);
    return false;
}

// The GUID of the partition the loader was started from.
static void find_partition(efi_handle device)
{
    static const struct efi_guid path_guid = EFI_DEVICE_PATH_GUID;
    const uint8_t *node;
    if (bs->handle_protocol(device, &path_guid, (void **)&node))
        return;
    for (int i = 0; i < 32 && node[0] != 0x7F; i++) {
        unsigned length = node[2] | node[3] << 8;
        if (length < 4)
            return;
        // Media, hard drive, with a GUID signature.
        if (node[0] == 4 && node[1] == 1 && length >= 42 && node[41] == 2)
            memcpy(handover.boot_partition, node + 24, 16);
        node += length;
    }
}

// The UEFI entry the record asks to start once (platform §4.1).
static void start_other(uint16_t other)
{
    static const struct efi_guid global = EFI_GLOBAL_VARIABLE_GUID;
    struct slot_record next = record;
    next.other = SLOT_NO_OTHER;
    if (!write_record(next))
        return;
    // Non-volatile, boot and runtime access.
    if (st->runtime->set_variable(u"BootNext", &global, 7, sizeof other, &other)) {
        say("cannot set BootNext");
        return;
    }
    st->runtime->reset_system(0, EFI_SUCCESS, 0, nullptr);
}

efi_status efi_main(efi_handle self, struct efi_system_table *system);

efi_status efi_main(efi_handle self, struct efi_system_table *system)
{
    st = system;
    bs = st->boot;
    bs->set_watchdog_timer(0, 0, 0, nullptr);

    static const struct efi_guid loaded = EFI_LOADED_IMAGE_GUID, fs_guid = EFI_FILE_SYSTEM_GUID;
    struct efi_loaded_image *image;
    struct efi_file_system *fs;
    if (bs->handle_protocol(self, &loaded, (void **)&image) ||
        bs->handle_protocol(image->device, &fs_guid, (void **)&fs) || fs->open_volume(fs, &root)) {
        say("cannot open the boot volume");
        return EFI_LOAD_ERROR;
    }

    find_record(image->device);
    struct slot_world world = {0};
    world.have_record = read_record();
    if (world.have_record && record.other != SLOT_NO_OTHER)
        start_other(record.other);

    static struct manifest manifests[2];
    bool readable[2];
    for (int s = 0; s < 2; s++) {
        readable[s] = read_manifest((enum slot_id)s, &manifests[s]);
        world.build[s] = readable[s] ? manifests[s].build : 0;
    }

    handover.magic = HANDOVER_MAGIC;
    handover.size = sizeof handover;
    handover.arch = ARCH;
    find_partition(image->device);

    // Each pass starts a slot or gives one up, so this ends.
    for (int pass = 0; pass < 6; pass++) {
        world.record = record;
        struct slot_plan plan = slot_choose(&world);
        if (plan.slot == SLOT_NONE)
            break;
        // A fallback to a slot the record does not call good: better than none.
        if (world.have_record && world.broken && world.record.state != SLOT_TRIAL &&
            !world.record.spare)
            say("slot %c is not known to work", 'a' + plan.slot);
        if (plan.write && !write_record(plan.record)) {
            say("the record cannot be written");
            world.unwritable = true;
            continue;
        }
        say("slot %c%s", 'a' + plan.slot, plan.trial ? ", trial" : "");
        handover.slot = plan.slot;
        handover.trial = plan.trial;
        if (readable[plan.slot] && load_slot(plan.slot, &manifests[plan.slot])) {
            load_node();
            start_stage(self);
        } else if (!readable[plan.slot]) {
            say("slot %c has no valid manifest", 'a' + plan.slot);
        }
        forget_files();
        world.record = record;
        if (slot_give_up(&world, plan.slot) && !write_record(world.record))
            world.unwritable = true;
    }
    say("no slot can be started");
    bs->stall(5'000'000);
    return EFI_LOAD_ERROR;
}
