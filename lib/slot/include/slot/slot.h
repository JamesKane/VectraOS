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

bool slot_record_decode(const uint8_t *bytes, size_t n, struct slot_record *out);
void slot_record_encode(const struct slot_record *r, uint8_t out[SLOT_SECTOR]);

// Picks the newer valid copy. A null or short copy is invalid. Returns false
// when neither is valid. *older is the copy to write next (0 or 1).
bool slot_record_read(const uint8_t *copy0, size_t n0, const uint8_t *copy1, size_t n1,
                      struct slot_record *out, unsigned *older);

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

bool manifest_decode(const uint8_t *bytes, size_t n, struct manifest *out);
// Returns the number of bytes written to out (MANIFEST_SIZE_MAX is enough), 0 on
// a manifest that cannot be encoded.
size_t manifest_encode(const struct manifest *m, uint8_t *out, size_t cap);

const struct manifest_file *manifest_find(const struct manifest *m, const char *name);
// True when data is the file the manifest describes.
bool manifest_check(const struct manifest_file *f, const void *data, size_t n);
