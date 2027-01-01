// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <espcore/espcore.h>
#include <rt/string.h>

// The one way the disk is written (§2): a file of the map by its own block
// number, or a copy of the record. No block number comes from a client.
bool esp_ready(struct esp *e); // writable, and the first flush is done
bool esp_flush(struct esp *e);
bool esp_put(struct esp *e, unsigned file, uint32_t index, uint32_t count, const void *data);
bool esp_get(struct esp *e, unsigned file, uint32_t index, uint32_t count, void *out);
uint32_t esp_blocks(const struct esp *e, unsigned file);
// SHA-256 of the file's first `size` bytes, read back from the disk.
bool esp_hash(struct esp *e, unsigned file, uint64_t size, uint8_t out[32]);
// Writes `next` over the older copy and flushes. On success it is the record; on
// failure nothing in memory moves, and the next write goes to the same copy.
bool esp_record_write(struct esp *e, struct slot_record next);

// The running slot as firmware booted it is committed, or needed no proof.
bool esp_proved(const struct esp *e);

bool esp_build_map(struct esp *e);
void esp_read_pairs(struct esp *e);

// An upload of one file: sequential bytes, whole blocks to the disk.
enum esp_error esp_stream(struct esp *e, struct esp_upload_file *f, uint64_t offset,
                          const uint8_t *data, size_t n);

// Words of a command line.
struct esp_word {
    const char *at;
    size_t n;
};
bool esp_next_word(const char **text, size_t *n, struct esp_word *out);
bool esp_word_is(struct esp_word w, const char *s);
bool esp_number(struct esp_word w, uint64_t *out);
// "SIZE:SHA256"
bool esp_size_hash(struct esp_word w, uint64_t *size, uint8_t sha256[32]);
