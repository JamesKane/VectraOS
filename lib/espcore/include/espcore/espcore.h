// SPDX-License-Identifier: BSD-2-Clause
// The ESP's only writer while the OS runs (M05-3): slot update, the slot record,
// commit and rollback, the node and store files, update-loader. It writes file
// data in place and never a FAT, a directory or FSInfo, but for the one
// directory block of update-loader (E5).
//
// Every call waits for its blocks. Nothing is allocated. One thread.
#pragma once
#include <fat32/fat32.h>
#include <slot/slot.h>

#define ESP_IO (64u * 1024) // of one read or write of the disk, at most
#define ESP_PAIR_MAX ESP_IO // of one copy of a node or store file
#define ESP_UPLOAD_MAX 4    // files in one update
#define ESP_NAME_MAX 16
#define ESP_PROBE_BYTES (SLOT_GPT_TABLE_MAX + FAT32_BLOCK_MAX)

// The disk. All three return false on an I/O error. A write may stay in the
// device's cache until a flush; flush is only called with nothing outstanding.
struct esp_disk {
    bool (*read)(void *ctx, uint64_t block, uint32_t count, void *out);
    bool (*write)(void *ctx, uint64_t block, uint32_t count, const void *data);
    bool (*flush)(void *ctx);
    void *ctx;
    uint32_t block_size; // 512 to 4096, a power of two
    uint64_t blocks;
};

// What BootInfo says of this boot.
struct esp_boot {
    enum slot_id slot; // booted by firmware
    bool trial;
    uint32_t warm_boots;
    uint8_t partition[16]; // the boot partition's unique GUID
    bool arm64;
};

// Where things are on a disk that has the boot partition.
struct esp_place {
    uint64_t first, blocks; // the ESP
    bool record;            // there is a record partition
    uint64_t copy[2];       // the blocks of the record's two copies
};

enum esp_error {
    ESP_OK,
    ESP_BUSY,
    ESP_TRIAL_RUNNING,
    ESP_READ_ONLY,
    ESP_UNKNOWN_NAME,
    ESP_NO_ROOM,
    ESP_INVALID,
    ESP_INCOMPLETE,
    ESP_MISMATCH,
    ESP_IO_ERROR,
    ESP_NOT_RUNNING,
    ESP_NOT_A_TRIAL,
    ESP_NO_SPARE,
    ESP_WRONG_MODE,
    ESP_UNCONFIRMED,
    ESP_ERRORS
};

const char *esp_error_name(enum esp_error e); // "ok", "busy", "trialRunning", ...

// The files of the map, in this order.
enum {
    ESP_BOOT_EFI, // of slot a; slot b's follow, ESP_SLOT_FILES on
    ESP_KERNEL,
    ESP_BOOTFS,
    ESP_CMDLINE,
    ESP_MANIFEST,
    ESP_SLOT_FILES,
    ESP_LOADER = 2 * ESP_SLOT_FILES,
    ESP_LOADER_OLD,
    ESP_LOADER_NEW,
    ESP_PAIR_FILES, // name.0 and name.1 of each pair
    ESP_PAIRS = 6,
    ESP_FILES = ESP_PAIR_FILES + 2 * ESP_PAIRS,
};
static_assert(ESP_FILES <= FAT32_FILES_MAX);

// "node/key", "node/trust", "node/net", "store/grants", "store/lock",
// "store/installs"; null past the last.
const char *esp_pair_name(unsigned pair);
#define ESP_NODE_PAIRS 3 // the first of them are the node files

struct esp_pair {
    bool usable; // both files are there and of one size that fits
    bool empty;  // neither copy is valid
    unsigned target;
    uint64_t next_seq;
};

enum esp_upload_kind : uint8_t {
    ESP_IDLE,
    ESP_UPDATE,  // of a slot
    ESP_LOADING, // update-loader
};

struct esp_upload_file {
    unsigned file; // of the map
    uint64_t size, written;
    uint8_t sha256[32];
    uint8_t tail[FAT32_BLOCK_MAX]; // the block not yet whole
};

struct esp {
    struct esp_disk disk;
    struct esp_boot boot;
    struct esp_place place;

    // Why nothing may be written, or null. Set once and kept.
    const char *read_only;
    bool flushed; // the first flush, before the first write (§4.1)
    struct fat32_map map;
    struct slot_record record;
    unsigned older; // the copy of the record to write next
    bool have_record;
    struct esp_pair pair[ESP_PAIRS];

    enum esp_upload_kind upload;
    enum slot_id target;
    unsigned tries;
    enum slot_mode mode;
    uint64_t build;
    char commit[41];
    unsigned files;
    struct esp_upload_file file[ESP_UPLOAD_MAX];

    // A test's: called after each step of an update is done (M05-3 §4.1), so
    // that power can be cut there. Null otherwise.
    void (*step)(const struct esp *e, unsigned step);

    struct fat32_scratch scratch;
    alignas(16) uint8_t io[ESP_IO];
    alignas(16) uint8_t copy[2][ESP_PAIR_MAX];
};

// Looks for the boot partition on a disk by its GPT, the backup only for a
// damaged primary (platform §4.1). buffer has ESP_PROBE_BYTES. False: this is
// not the disk, or it cannot be read.
bool esp_probe(const struct esp_disk *disk, const uint8_t partition[16], uint8_t *buffer,
               struct esp_place *out);

// Reads the map, the record and the node files. Writes nothing. What is wrong
// leaves the service read-only, and `read_only` says why.
void esp_open(struct esp *e, const struct esp_disk *disk, const struct esp_boot *boot,
              const struct esp_place *place);

// Whether this boot is proved: not a warm boot, and not a trial that is not
// committed.
bool esp_confirmed(const struct esp *e);

// ---- update (§3.2, §4.1) ----

// The words after "begin": tries=N mode=M build=B commit=HEX NAME=SIZE:SHA256...
enum esp_error esp_begin(struct esp *e, const char *text, size_t n);
// Sequential bytes of one of the declared names.
enum esp_error esp_write(struct esp *e, const char *name, uint64_t offset, const uint8_t *data,
                         size_t n);
// All bytes are in: verify them and arm the trial.
enum esp_error esp_stage(struct esp *e);
// The session is gone, or asked: nothing further is written. Also for a loader
// being written.
void esp_abort(struct esp *e);

// ---- the record (§3.3) ----

enum esp_error esp_commit(struct esp *e, bool automatic);
enum esp_error esp_rollback(struct esp *e);
enum esp_error esp_other(struct esp *e, uint16_t entry); // UEFI Boot####, once

// ---- node and store files (§3.4) ----

// The current body, good until the next call. An empty pair gives 0 bytes.
enum esp_error esp_pair_read(struct esp *e, unsigned pair, const uint8_t **body, size_t *n);
enum esp_error esp_pair_write(struct esp *e, unsigned pair, const uint8_t *body, size_t n);

// ---- update-loader (§3.5) ----

// "SIZE:SHA256"
enum esp_error esp_loader_begin(struct esp *e, const char *text, size_t n);
enum esp_error esp_loader_write(struct esp *e, uint64_t offset, const uint8_t *data, size_t n);
enum esp_error esp_loader_swap(struct esp *e);

// ---- status ----

// Lines of text. Returns the length, cut to cap.
size_t esp_status(struct esp *e, char *out, size_t cap);
