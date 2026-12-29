// SPDX-License-Identifier: BSD-2-Clause
// Grant records (system §5.1, §7.3): a badge's cookie is the id of one of these,
// and a restarted server asks for its own. Ids are never reused and never have
// bit 63, which lib/session's session badges set; 0 is no record. Pure: the
// caller owns the storage and mints the badges.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define GRANT_PATH_MAX 256  // with the NUL
#define GRANT_WORDS_MAX 256 // every word with its NUL
#define GRANT_SESSION_BIT (1ull << 63)

struct grant {
    uint64_t id;     // 0: free
    uint32_t server; // the unit whose endpoint the badge is on
    uint64_t client; // who it was made for: the caller's id of a unit or process
    uint32_t rights; // of the subtree
    uint16_t word_count, words_length;
    char path[GRANT_PATH_MAX]; // the subtree, "/" for all of the tree
    char words[GRANT_WORDS_MAX];
};

struct grant_table {
    struct grant *record;
    size_t capacity;
    uint64_t next;
};

void grant_table_init(struct grant_table *t, struct grant *record, size_t capacity);
// The new record's id, or 0: the table is full, the path does not begin with '/',
// or the path or the words are too long.
uint64_t grant_add(struct grant_table *t, uint32_t server, uint64_t client, const char *path,
                   uint32_t rights, const char *const *words, unsigned word_count);
const struct grant *grant_find(const struct grant_table *t, uint64_t id);
// The badge's last handle closed.
bool grant_drop(struct grant_table *t, uint64_t id);
// A client is gone: all it was handed goes. The number dropped.
size_t grant_drop_client(struct grant_table *t, uint64_t client);
// A server's records, for one that asks for its table: start with *cursor 0.
const struct grant *grant_next(const struct grant_table *t, uint32_t server, size_t *cursor);
// The words of a record, one at a time: start with *at 0, nullptr at the end.
const char *grant_word(const struct grant *g, size_t *at);
