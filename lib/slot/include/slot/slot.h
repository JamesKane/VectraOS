// SPDX-License-Identifier: BSD-2-Clause
// The slot record, the manifest and the loader's decisions (platform §3.1,
// §3.2, §4.2). Pure: bytes in, decision and record out. Used by the loader, by
// update and by the tests.
#pragma once
#include <stddef.h>
#include <stdint.h>

// ---- record ----

#define SLOT_SECTOR 512
#define SLOT_RECORD_SIZE 32
#define SLOT_NO_OTHER 0xFFFF
#define SLOT_TRIES_DEFAULT 3

enum slot_id : uint8_t {
    SLOT_A,
    SLOT_B,
    SLOT_NONE = 0xFF,
};

enum slot_state : uint8_t {
    SLOT_COMMITTED,
    SLOT_TRIAL,
    SLOT_FAILED,
};

enum slot_mode : uint8_t {
    SLOT_CONFIRMED,
    SLOT_AUTO,
    SLOT_MANUAL,
};

struct slot_record {
    uint64_t seq;
    enum slot_id active, good;
    enum slot_state state;
    uint8_t tries;
    bool spare; // the slot that is not good holds the previous system, whole
    enum slot_mode mode;
    uint16_t other; // a UEFI Boot#### to start once, or SLOT_NO_OTHER
};

uint32_t slot_crc32(const void *data, size_t n);
// The CRC of what gave `before` followed by these bytes; `before` starts at 0.
uint32_t slot_crc32_more(uint32_t before, const void *data, size_t n);

bool slot_record_decode(const uint8_t *bytes, size_t n, struct slot_record *out);
void slot_record_encode(const struct slot_record *r, uint8_t out[SLOT_SECTOR]);

// Picks the newer valid copy. A null or short copy is invalid. Returns false
// when neither is valid. *older is the copy to write next (0 or 1).
bool slot_record_read(const uint8_t *copy0, size_t n0, const uint8_t *copy1, size_t n1,
                      struct slot_record *out, unsigned *older);

// ---- where the record is kept ----

// The record's two copies are two sectors of a partition of their own type on
// the ESP's disk, written by block, so that writing one touches nothing else
// (platform §3.2). The type is 00CFD01E-5B09-4E7E-B234-E29CF89B1319, here as a
// GPT holds it.
#define SLOT_PART_TYPE                                                                             \
    {0x1e, 0xd0, 0xcf, 0x00, 0x09, 0x5b, 0x7e, 0x4e, 0xb2, 0x34, 0xe2, 0x9c, 0xf8, 0x9b, 0x13, 0x19}
#define SLOT_PART_BYTES (UINT64_C(1) << 20) // at least; the copies are half of it apart
#define SLOT_GPT_TABLE_MAX (32 * 1024)      // the entries of a longer table are not read

struct slot_gpt {
    uint64_t table; // first block of the entry array
    uint32_t count, entry_size, table_crc;
    uint64_t first_usable, last_usable;
};

// The GPT header in `block`, which was read from block `at`. The disk is not
// trusted: false unless the table it describes can be read and lies on the disk.
bool slot_gpt_header(const uint8_t *block, uint32_t block_size, uint64_t at, uint64_t last_block,
                     struct slot_gpt *out);
// The blocks the entry array fills.
uint32_t slot_gpt_blocks(const struct slot_gpt *g, uint32_t block_size);
enum slot_gpt_result {
    SLOT_GPT_DAMAGED, // the array is not what the header says: try the other header
    SLOT_GPT_NONE,    // whole, and it has no record partition to use
    SLOT_GPT_FOUND,
};

// Looks in the entry array for the record partition. copy[i] is the block that
// holds record copy i. `esp` is the first block of the partition the loader was
// started from: a table that has no partition there is not the disk's.
enum slot_gpt_result slot_gpt_find(const struct slot_gpt *g, const uint8_t *table,
                                   uint32_t block_size, uint64_t esp, uint64_t copy[2]);

// ---- the loader's decisions ----

struct slot_world {
    bool have_record;
    struct slot_record record;
    unsigned broken;   // bit per slot: it failed to verify or to start
    uint64_t build[2]; // manifest build numbers, 0 if unreadable
    bool unwritable;   // writing the record has failed
};

struct slot_plan {
    enum slot_id slot; // SLOT_NONE: nothing can be started
    bool trial;
    bool write; // store `record` (with seq one higher) before reading the slot
    struct slot_record record;
};

struct slot_plan slot_choose(const struct slot_world *w);

// The boot stage of `slot` returned, or its files did not verify. Updates the
// world so that the next slot_choose moves on. Returns true if *record changed
// and must be written.
bool slot_give_up(struct slot_world *w, enum slot_id slot);

// ---- operations (update, M5) ----

enum slot_error {
    SLOT_OK,
    SLOT_NO_RECORD,
    SLOT_TRIAL_RUNNING,
    SLOT_BAD_TRIES,
    SLOT_NOT_A_TRIAL,
    SLOT_NOT_RUNNING,
    SLOT_NO_SPARE,
};

enum slot_error slot_inactive(const struct slot_record *r, enum slot_id running, enum slot_id *out);
enum slot_error slot_writing(struct slot_record *r, enum slot_id running);
enum slot_error slot_stage(struct slot_record *r, enum slot_id written, unsigned tries,
                           enum slot_mode mode);
enum slot_error slot_commit(struct slot_record *r, enum slot_id running);
enum slot_error slot_rollback(struct slot_record *r, enum slot_id running);

// ---- node and store files ----

// A file the running system rewrites is two copies, name.0 and name.1, each a
// header of magic "VXNF", version, sequence number, length and CRC, then the
// body (M05-3 §3.4). The files have a fixed size; what follows the body is
// ignored.
#define SLOT_ENVELOPE_HEADER 24

struct slot_envelope {
    uint64_t seq;
    const uint8_t *body; // inside the copy decoded
    size_t length;
};

// `n` is how much of the copy was read: a length that does not fit in it makes
// the copy invalid.
bool slot_envelope_decode(const uint8_t *copy, size_t n, struct slot_envelope *out);

struct slot_envelope_pair {
    bool empty;                   // neither copy is valid
    struct slot_envelope current; // zero when empty
    unsigned target;              // the copy to write next, 0 or 1
    uint64_t next_seq;            // and its sequence number
};

// Picks the valid copy with the higher sequence number. A null or short copy is
// invalid. The other copy is the one to write; after a write or its flush fails,
// pick again from the same bytes, so that the same copy is the target.
void slot_envelope_pick(const uint8_t *copy0, size_t n0, const uint8_t *copy1, size_t n1,
                        struct slot_envelope_pair *out);

// Fills all `cap` bytes of `out`: the header, the body and zeros. Returns the
// bytes that carry meaning, or 0 if the body does not fit. `body` may not lie in
// `out`.
size_t slot_envelope_encode(uint64_t seq, const void *body, size_t length, uint8_t *out,
                            size_t cap);

// ---- manifest ----

#define MANIFEST_FILES_MAX 16
#define MANIFEST_NAME 24
#define MANIFEST_SIZE_MAX (64 + MANIFEST_FILES_MAX * 64 + 4)

enum manifest_arch : uint16_t {
    MANIFEST_ARM64 = 1,
    MANIFEST_AMD64 = 2,
};

struct manifest_file {
    char name[MANIFEST_NAME]; // NUL-terminated
    uint64_t size;
    uint8_t sha256[32];
};

struct manifest {
    enum manifest_arch arch;
    uint64_t build;
    char commit[41]; // NUL-terminated
    uint32_t count;
    struct manifest_file file[MANIFEST_FILES_MAX];
};

// The manifest is as long as its own size field says; the `n` bytes given may go
// on past it, as a file of fixed size does (M05-3 §3.6).
bool manifest_decode(const uint8_t *bytes, size_t n, struct manifest *out);
// Returns the number of bytes written to out (MANIFEST_SIZE_MAX is enough), 0 on
// a manifest that cannot be encoded.
size_t manifest_encode(const struct manifest *m, uint8_t *out, size_t cap);

const struct manifest_file *manifest_find(const struct manifest *m, const char *name);
// True when data is the file the manifest describes.
bool manifest_check(const struct manifest_file *f, const void *data, size_t n);
