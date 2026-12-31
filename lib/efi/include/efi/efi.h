// SPDX-License-Identifier: BSD-2-Clause
// The parts of UEFI the loader and boot stage call. Names and layouts follow the
// UEFI specification; offsets are asserted below.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef uint64_t efi_status;
typedef void *efi_handle;
typedef uint16_t char16;

#define EFI_SUCCESS 0
#define EFI_ERROR_BIT UINT64_C(0x8000000000000000)
#define EFI_LOAD_ERROR (EFI_ERROR_BIT | 1)
#define EFI_INVALID_PARAMETER (EFI_ERROR_BIT | 2)
#define EFI_BUFFER_TOO_SMALL (EFI_ERROR_BIT | 5)

struct efi_guid {
    uint32_t a;
    uint16_t b, c;
    uint8_t d[8];
};

struct efi_table_header {
    uint64_t signature;
    uint32_t revision, size, crc, reserved;
};

struct efi_text_output {
    void *reset;
    efi_status (*output_string)(struct efi_text_output *, const char16 *);
};

enum efi_allocate_type {
    EFI_ALLOCATE_ANY,
    EFI_ALLOCATE_MAX,
    EFI_ALLOCATE_ADDRESS,
};

enum efi_memory_type {
    EFI_RESERVED,
    EFI_LOADER_CODE,
    EFI_LOADER_DATA,
    EFI_BOOT_CODE,
    EFI_BOOT_DATA,
    EFI_RUNTIME_CODE,
    EFI_RUNTIME_DATA,
    EFI_CONVENTIONAL,
    EFI_UNUSABLE,
    EFI_ACPI_RECLAIM,
    EFI_ACPI_NVS,
    EFI_MMIO,
    EFI_MMIO_PORT,
    EFI_PAL_CODE,
    EFI_PERSISTENT,
};

struct efi_memory_descriptor {
    uint32_t type, pad;
    uint64_t physical, virtual_address, pages, attribute;
};

struct efi_boot_services {
    struct efi_table_header header;
    void *raise_tpl, *restore_tpl;
    efi_status (*allocate_pages)(int type, int memory_type, size_t pages, uint64_t *address);
    efi_status (*free_pages)(uint64_t address, size_t pages);
    efi_status (*get_memory_map)(size_t *size, void *map, size_t *key, size_t *entry_size,
                                 uint32_t *version);
    void *allocate_pool, *free_pool;
    void *create_event, *set_timer, *wait_for_event, *signal_event, *close_event, *check_event;
    void *install_protocol, *reinstall_protocol, *uninstall_protocol;
    efi_status (*handle_protocol)(efi_handle, const struct efi_guid *, void **);
    void *reserved, *register_notify, *locate_handle;
    efi_status (*locate_device_path)(const struct efi_guid *, const void **path,
                                     efi_handle *device);
    void *install_table;
    efi_status (*load_image)(uint8_t boot_policy, efi_handle parent, void *device_path,
                             void *source, size_t size, efi_handle *image);
    efi_status (*start_image)(efi_handle image, size_t *exit_size, char16 **exit_data);
    efi_status (*exit)(efi_handle image, efi_status status, size_t size, char16 *data);
    void *unload_image;
    efi_status (*exit_boot_services)(efi_handle image, size_t key);
    void *next_monotonic;
    efi_status (*stall)(size_t microseconds);
    efi_status (*set_watchdog_timer)(size_t seconds, uint64_t code, size_t data_size, char16 *data);
    void *connect_controller, *disconnect_controller, *open_protocol, *close_protocol,
        *open_protocol_information, *protocols_per_handle, *locate_handle_buffer;
    efi_status (*locate_protocol)(const struct efi_guid *, void *registration, void **);
};

static_assert(offsetof(struct efi_boot_services, allocate_pages) == 40);
static_assert(offsetof(struct efi_boot_services, handle_protocol) == 152);
static_assert(offsetof(struct efi_boot_services, locate_device_path) == 184);
static_assert(offsetof(struct efi_boot_services, load_image) == 200);
static_assert(offsetof(struct efi_boot_services, exit) == 216);
static_assert(offsetof(struct efi_boot_services, exit_boot_services) == 232);
static_assert(offsetof(struct efi_boot_services, set_watchdog_timer) == 256);
static_assert(offsetof(struct efi_boot_services, locate_protocol) == 320);

struct efi_time {
    uint16_t year;
    uint8_t month, day, hour, minute, second, pad1;
    uint32_t nanosecond;
    int16_t time_zone; // minutes from UTC, 2047 if unspecified
    uint8_t daylight, pad2;
};

struct efi_runtime_services {
    struct efi_table_header header;
    efi_status (*get_time)(struct efi_time *, void *capabilities);
    void *set_time, *get_wakeup_time, *set_wakeup_time, *set_virtual_address_map, *convert_pointer,
        *get_variable, *get_next_variable_name;
    efi_status (*set_variable)(const char16 *name, const struct efi_guid *, uint32_t attributes,
                               size_t size, const void *data);
    void *next_high_count;
    void (*reset_system)(int type, efi_status, size_t size, const void *data);
};

static_assert(offsetof(struct efi_runtime_services, set_variable) == 88);
static_assert(offsetof(struct efi_runtime_services, reset_system) == 104);

struct efi_configuration_table {
    struct efi_guid guid;
    void *table;
};

struct efi_system_table {
    struct efi_table_header header;
    char16 *vendor;
    uint32_t revision;
    efi_handle console_in_handle;
    void *console_in;
    efi_handle console_out_handle;
    struct efi_text_output *console_out;
    efi_handle error_handle;
    struct efi_text_output *error;
    struct efi_runtime_services *runtime;
    struct efi_boot_services *boot;
    size_t table_count;
    struct efi_configuration_table *tables;
};

static_assert(offsetof(struct efi_system_table, console_out) == 64);
static_assert(offsetof(struct efi_system_table, boot) == 96);
static_assert(offsetof(struct efi_system_table, tables) == 112);

struct efi_loaded_image {
    uint32_t revision;
    efi_handle parent;
    struct efi_system_table *system;
    efi_handle device;
    void *file_path, *reserved;
    uint32_t load_options_size;
    void *load_options;
    void *image_base;
    uint64_t image_size;
};

static_assert(offsetof(struct efi_loaded_image, load_options) == 56);

#define EFI_FILE_READ UINT64_C(1)
#define EFI_FILE_WRITE UINT64_C(2)
#define EFI_FILE_DIRECTORY UINT64_C(0x10)

struct efi_file {
    uint64_t revision;
    efi_status (*open)(struct efi_file *, struct efi_file **, const char16 *name, uint64_t mode,
                       uint64_t attributes);
    efi_status (*close)(struct efi_file *);
    void *delete_file;
    efi_status (*read)(struct efi_file *, size_t *size, void *buffer);
    efi_status (*write)(struct efi_file *, size_t *size, const void *buffer);
    void *get_position;
    efi_status (*set_position)(struct efi_file *, uint64_t position);
    void *get_info, *set_info;
    efi_status (*flush)(struct efi_file *);
};

struct efi_file_info {
    uint64_t size, file_size, physical_size;
    struct efi_time created, accessed, modified;
    uint64_t attribute;
    char16 name[];
};

struct efi_file_system {
    uint64_t revision;
    efi_status (*open_volume)(struct efi_file_system *, struct efi_file **root);
};

struct efi_block_media {
    uint32_t media_id;
    uint8_t removable, present, logical_partition, read_only, write_caching;
    uint32_t block_size, io_align;
    uint64_t last_block;
};

static_assert(offsetof(struct efi_block_media, block_size) == 12);
static_assert(offsetof(struct efi_block_media, last_block) == 24);

struct efi_block_io {
    uint64_t revision;
    struct efi_block_media *media;
    void *reset;
    efi_status (*read_blocks)(struct efi_block_io *, uint32_t media_id, uint64_t lba, size_t bytes,
                              void *buffer);
    efi_status (*write_blocks)(struct efi_block_io *, uint32_t media_id, uint64_t lba, size_t bytes,
                               const void *buffer);
    efi_status (*flush_blocks)(struct efi_block_io *);
};

struct efi_graphics_info {
    uint32_t version, width, height, pixel_format;
    uint32_t mask[4];
    uint32_t pixels_per_line;
};

struct efi_graphics_mode {
    uint32_t max_mode, mode;
    struct efi_graphics_info *info;
    size_t info_size;
    uint64_t frame_buffer;
    size_t frame_buffer_size;
};

struct efi_graphics {
    void *query_mode, *set_mode, *blt;
    struct efi_graphics_mode *mode;
};

struct efi_rng {
    void *get_info;
    efi_status (*get_rng)(struct efi_rng *, const struct efi_guid *algorithm, size_t length,
                          uint8_t *out);
};

#define EFI_LOADED_IMAGE_GUID                                                                      \
    {0x5b1b31a1, 0x9562, 0x11d2, {0x8e, 0x3f, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}}
#define EFI_FILE_SYSTEM_GUID                                                                       \
    {0x964e5b22, 0x6459, 0x11d2, {0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}}
#define EFI_DEVICE_PATH_GUID                                                                       \
    {0x09576e91, 0x6d3f, 0x11d2, {0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}}
#define EFI_BLOCK_IO_GUID                                                                          \
    {0x964e5b21, 0x6459, 0x11d2, {0x8e, 0x39, 0x00, 0xa0, 0xc9, 0x69, 0x72, 0x3b}}
#define EFI_GRAPHICS_GUID                                                                          \
    {0x9042a9de, 0x23dc, 0x4a38, {0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a}}
#define EFI_RNG_GUID {0x3152bca5, 0xeade, 0x433d, {0x86, 0x2e, 0xc0, 0x1c, 0xdc, 0x29, 0x1f, 0x44}}
#define EFI_ACPI_GUID {0x8868e871, 0xe4f1, 0x11d3, {0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81}}
#define EFI_GLOBAL_VARIABLE_GUID                                                                   \
    {0x8be4df61, 0x93ca, 0x11d2, {0xaa, 0x0d, 0x00, 0xe0, 0x98, 0x03, 0x2b, 0x8c}}
