// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <rt/test.h>
#include <grants/grants.h>

static struct grant records[3];

int main(void)
{
    struct grant_table t;
    grant_table_init(&t, records, 3);
    static const char *const words[] = {"proto=noise-ik", "a b", ""};
    uint64_t a = grant_add(&t, 1, 10, "/", 7, words, 3);
    uint64_t b = grant_add(&t, 1, 11, "/lib/man", 1, nullptr, 0);
    uint64_t c = grant_add(&t, 2, 10, "/x", 1, words, 1);
    CHECK(a && b && c && a != b && b != c);
    CHECK(!((a | b | c) & GRANT_SESSION_BIT));
    CHECK(!grant_add(&t, 1, 1, "/", 0, nullptr, 0)); // full
    CHECK(!grant_find(&t, 0) && !grant_find(&t, 999));

    const struct grant *g = grant_find(&t, a);
    CHECK(g && g->server == 1 && g->client == 10 && g->rights == 7 && !strcmp(g->path, "/"));
    size_t at = 0;
    CHECK(!strcmp(grant_word(g, &at), words[0]) && !strcmp(grant_word(g, &at), "a b"));
    CHECK(!strcmp(grant_word(g, &at), "") && !grant_word(g, &at));
    CHECK(!strcmp(grant_find(&t, b)->path, "/lib/man"));

    size_t cursor = 0, n = 0;
    while ((g = grant_next(&t, 1, &cursor)))
        n += g->id == a || g->id == b;
    CHECK(n == 2);

    CHECK(grant_drop(&t, b) && !grant_drop(&t, b) && !grant_find(&t, b));
    uint64_t d = grant_add(&t, 3, 12, "/", 0, nullptr, 0);
    CHECK(d && d != b); // an id is never used again
    CHECK(grant_drop_client(&t, 10) == 2 && !grant_find(&t, a) && !grant_find(&t, c));

    char long_text[GRANT_WORDS_MAX + 1];
    memset(long_text, 'x', sizeof long_text - 1);
    long_text[sizeof long_text - 1] = '\0';
    CHECK(!grant_add(&t, 1, 1, long_text, 0, nullptr, 0));
    const char *one[] = {long_text};
    CHECK(!grant_add(&t, 1, 1, "/", 0, one, 1));
    long_text[GRANT_WORDS_MAX - 1] = '\0';
    char path[GRANT_PATH_MAX + 1] = "/";
    memset(path + 1, 'p', sizeof path - 2);
    CHECK(!grant_add(&t, 1, 1, path, 0, nullptr, 0)); // one too long
    path[GRANT_PATH_MAX - 1] = '\0';
    uint64_t p = grant_add(&t, 1, 1, path, 0, nullptr, 0);
    CHECK(p && grant_drop(&t, p));
    CHECK(grant_add(&t, 1, 1, "/", 0, one, 1)); // exactly fits
    t.next = GRANT_SESSION_BIT;
    CHECK(!grant_add(&t, 1, 1, "/", 0, nullptr, 0));
    CHECK(!grant_add(&t, 1, 1, "x", 0, nullptr, 0));
    return TEST_RESULT();
}
