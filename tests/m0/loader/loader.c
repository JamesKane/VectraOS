// SPDX-License-Identifier: BSD-2-Clause
// The M0 boot proof's loader (M00-1 §4.2). M1's loader replaces it.
#include <stddef.h>
#include <stdint.h>
#include <elf/elf.h>

typedef uint64_t efi_status; // 0 is success
typedef void *efi_handle;
typedef uint16_t char16;

struct efi_guid {
    uint32_t a;
    uint16_t b, c;
    uint8_t d[8];
};

struct table_header {
    uint64_t signature;
    uint32_t revision, size, crc, reserved;
};

struct text_output {
    void *reset;
    efi_status (*output_string)(struct text_output *, const char16 *);
};

struct boot_services {
    struct table_header header;
    void *raise_tpl, *restore_tpl;
    efi_status (*allocate_pages)(int type, int memory_type, size_t pages, uint64_t *address);
    void *free_pages;
    efi_status (*get_memory_map)(size_t *size, void *map, size_t *key, size_t *entry_size,
                                 uint32_t *version);
    void *allocate_pool, *free_pool;
    void *create_event, *set_timer, *wait_for_event, *signal_event, *close_event, *check_event;
    void *install_protocol, *reinstall_protocol, *uninstall_protocol;
    efi_status (*handle_protocol)(efi_handle, const struct efi_guid *, void **);
    void *reserved, *register_notify, *locate_handle, *locate_device_path, *install_table;
    void *load_image, *start_image, *exit, *unload_image;
    efi_status (*exit_boot_services)(efi_handle image, size_t key);
};

static_assert(offsetof(struct boot_services, allocate_pages) == 40);
static_assert(offsetof(struct boot_services, handle_protocol) == 152);
static_assert(offsetof(struct boot_services, exit_boot_services) == 232);

struct system_table {
    struct table_header header;
    char16 *vendor;
    uint32_t revision;
    efi_handle console_in_handle;
    void *console_in;
    efi_handle console_out_handle;
    struct text_output *console_out;
    efi_handle error_handle;
    struct text_output *error;
    void *runtime;
    struct boot_services *boot;
};

static_assert(offsetof(struct system_table, console_out) == 64);
static_assert(offsetof(struct system_table, boot) == 96);

struct loaded_image {
    uint32_t revision;
    efi_handle parent;
    struct system_table *system;
    efi_handle device;
};

struct file {
    uint64_t revision;
    efi_status (*open)(struct file *, struct file **, const char16 *name, uint64_t mode,
                       uint64_t attributes);
    efi_status (*close)(struct file *);
    void *delete;
    efi_status (*read)(struct file *, size_t *size, void *buffer);
};

struct file_system {
    uint64_t revision;
    efi_status (*open_volume)(struct file_system *, struct file **root);
};

enum { ALLOCATE_ANY = 0, LOADER_CODE = 1, LOADER_DATA = 2 };

static const struct efi_guid loaded_image_guid = {
    0x5b1b31a1, 0x9562, 0x11d2, {0x8e, 0x3f, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}};
static const struct efi_guid file_system_guid = {
    0x964e5b22, 0x6459, 0x11d2, {0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}};

enum { MAX_IMAGE = 16 << 20 };

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#define ENTRY_ABI
#else
#define MACHINE ELF_AMD64
#define ENTRY_ABI __attribute__((sysv_abi))
#endif

typedef ENTRY_ABI void entry_fn(void);

// New code must reach memory before it is fetched.
static void publish_code(const uint8_t *at, size_t size)
{
#if defined(__aarch64__)
    uint64_t ctr;
    __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    size_t dline = 4u << (ctr >> 16 & 15), iline = 4u << (ctr & 15);
    for (size_t i = 0; i < size; i += dline)
        __asm__ volatile("dc cvau, %0" : : "r"(at + i) : "memory");
    __asm__ volatile("dsb ish" : : : "memory");
    for (size_t i = 0; i < size; i += iline)
        __asm__ volatile("ic ivau, %0" : : "r"(at + i) : "memory");
    __asm__ volatile("dsb ish\n\tisb" : : : "memory");
#else
    (void)at;
    (void)size;
#endif
}

static efi_status fail(struct system_table *st, const char16 *why)
{
    st->console_out->output_string(st->console_out, u"loader: ");
    st->console_out->output_string(st->console_out, why);
    st->console_out->output_string(st->console_out, u"\r\n");
    return 0x8000000000000001; // EFI_LOAD_ERROR
}

efi_status efi_main(efi_handle image, struct system_table *st);

efi_status efi_main(efi_handle image, struct system_table *st)
{
    struct boot_services *bs = st->boot;
    struct loaded_image *self;
    struct file_system *fs;
    struct file *root, *file;
    if (bs->handle_protocol(image, &loaded_image_guid, (void **)&self) ||
        bs->handle_protocol(self->device, &file_system_guid, (void **)&fs) ||
        fs->open_volume(fs, &root) || root->open(root, &file, u"\\vectra\\proof.elf", 1, 0))
        return fail(st, u"cannot open \\vectra\\proof.elf");

    uint64_t at = 0;
    if (bs->allocate_pages(ALLOCATE_ANY, LOADER_DATA, MAX_IMAGE / ELF_PAGE, &at))
        return fail(st, u"no memory for the file");
    void *bytes = (void *)at;
    size_t size = MAX_IMAGE;
    if (file->read(file, &size, bytes) || size == MAX_IMAGE)
        return fail(st, u"cannot read the file, or it is too large");
    file->close(file);

    struct elf elf;
    if (elf_open(&elf, bytes, size, MACHINE, MAX_IMAGE))
        return fail(st, u"the program is refused");
    uint64_t base = 0;
    if (bs->allocate_pages(ALLOCATE_ANY, LOADER_CODE, elf.memory_size / ELF_PAGE, &base))
        return fail(st, u"no memory for the program");
    if (elf_load(&elf, (void *)base, base))
        return fail(st, u"the program cannot be relocated");
    publish_code((const uint8_t *)base, elf.memory_size);

    static uint8_t map[64 * 1024];
    bool gone = false;
    for (int attempt = 0; attempt < 2 && !gone; attempt++) {
        size_t map_size = sizeof map, key, entry_size;
        uint32_t version;
        if (bs->get_memory_map(&map_size, map, &key, &entry_size, &version))
            return fail(st, u"no memory map");
        gone = !bs->exit_boot_services(image, key);
    }
    if (!gone)
        return fail(st, u"cannot leave boot services");

#if defined(__aarch64__)
    __asm__ volatile("msr daifset, #0xf");
#else
    __asm__ volatile("cli");
#endif
    ((entry_fn *)(base + elf.entry))();
    for (;;) {
    }
}
