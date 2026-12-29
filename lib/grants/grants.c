// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <grants/grants.h>

void grant_table_init(struct grant_table *t, struct grant *record, size_t capacity)
{
    *t = (struct grant_table){.record = record, .capacity = capacity, .next = 1};
    for (size_t i = 0; i < capacity; i++)
        record[i].id = 0;
}

uint64_t grant_add(struct grant_table *t, uint32_t server, uint64_t client, const char *path,
                   uint32_t rights, const char *const *words, unsigned word_count)
{
    size_t path_length = strlen(path), length = 0;
    if (*path != '/' || path_length >= GRANT_PATH_MAX || t->next & GRANT_SESSION_BIT)
        return 0;
    for (unsigned i = 0; i < word_count; i++) {
        size_t n = strlen(words[i]) + 1;
        if (n > GRANT_WORDS_MAX - length)
            return 0;
        length += n;
    }
    for (size_t i = 0; i < t->capacity; i++) {
        struct grant *g = &t->record[i];
        if (g->id)
            continue;
        *g = (struct grant){
            .id = t->next++,
            .server = server,
            .client = client,
            .rights = rights,
            .word_count = (uint16_t)word_count,
            .words_length = (uint16_t)length,
        };
        memcpy(g->path, path, path_length + 1);
        char *out = g->words;
        for (unsigned k = 0; k < word_count; k++) {
            size_t n = strlen(words[k]) + 1;
            memcpy(out, words[k], n);
            out += n;
        }
        return g->id;
    }
    return 0;
}

static struct grant *find(const struct grant_table *t, uint64_t id)
{
    for (size_t i = 0; id && i < t->capacity; i++) {
        if (t->record[i].id == id)
            return &t->record[i];
    }
    return nullptr;
}

const struct grant *grant_find(const struct grant_table *t, uint64_t id)
{
    return find(t, id);
}

bool grant_drop(struct grant_table *t, uint64_t id)
{
    struct grant *g = find(t, id);
    if (g)
        g->id = 0;
    return g;
}

size_t grant_drop_client(struct grant_table *t, uint64_t client)
{
    size_t n = 0;
    for (size_t i = 0; i < t->capacity; i++) {
        if (t->record[i].id && t->record[i].client == client) {
            t->record[i].id = 0;
            n++;
        }
    }
    return n;
}

const struct grant *grant_next(const struct grant_table *t, uint32_t server, size_t *cursor)
{
    while (*cursor < t->capacity) {
        const struct grant *g = &t->record[(*cursor)++];
        if (g->id && g->server == server)
            return g;
    }
    return nullptr;
}

const char *grant_word(const struct grant *g, size_t *at)
{
    if (*at >= g->words_length)
        return nullptr;
    const char *word = g->words + *at;
    *at += strlen(word) + 1;
    return word;
}
