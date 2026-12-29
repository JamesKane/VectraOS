// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include <rt/test.h>
#include <textrec/textrec.h>

// The words of a whole text, one line each as "line:[word][word]"; '>' marks an
// indented line and '|' the '=' that splits.
static char out[1024];

static const char *lex(const char *text)
{
    char scratch[256];
    struct textrec r;
    textrec_open(&r, text, strlen(text), scratch);
    size_t n = 0;
    out[0] = '\0';
    while (textrec_line(&r) == TEXTREC_OK) {
        n += (size_t)snprintf(out + n, sizeof out - n, "%s%u:", r.indented ? ">" : "", r.line);
        struct textrec_word w;
        enum textrec_status status;
        while ((status = textrec_next(&r, &w)) == TEXTREC_OK) {
            if (textrec_has_value(&w))
                n += (size_t)snprintf(out + n, sizeof out - n, "[%.*s|%s]", (int)w.split, w.text,
                                      w.text + w.split + 1);
            else
                n += (size_t)snprintf(out + n, sizeof out - n, "[%s]", w.text);
        }
        if (status == TEXTREC_UNTERMINATED)
            n += (size_t)snprintf(out + n, sizeof out - n, "!");
        n += (size_t)snprintf(out + n, sizeof out - n, ";");
    }
    return out;
}

static void test_lexing(void)
{
    CHECK(!strcmp(lex(""), ""));
    CHECK(!strcmp(lex("\n # only a comment\n\t\r\n"), ""));
    CHECK(!strcmp(lex("service  net\r\n"), "1:[service][net];"));
    CHECK(!strcmp(lex("a b#c # d\n#e\nf"), "1:[a][b#c];3:[f];"));
    CHECK(!strcmp(lex("\n\nx\n  y z\n\tw"), "3:[x];>4:[y][z];>5:[w];"));
    CHECK(!strcmp(lex("'a b' c'' 'it''s' ''"), "1:[a b][c][it's][];"));
    CHECK(!strcmp(lex("x'#'y '#z'"), "1:[x#y][#z];"));
    CHECK(!strcmp(lex("a=b c= =d e=f=g 'h=i' j'='k=l m='n o'"),
                  "1:[a|b][c|][|d][e|f=g][h=i][j=k|l][m|n o];"));
    CHECK(!strcmp(lex("a 'open\nb"), "1:[a]!;2:[b];"));
    // A line left half read is skipped, quotes and all.
    char scratch[64];
    struct textrec r;
    struct textrec_word w;
    textrec_open(&r, "a 'b\nc", 6, scratch);
    CHECK(textrec_next(&r, &w) == TEXTREC_END); // no line yet
    CHECK(textrec_line(&r) == TEXTREC_OK && textrec_line(&r) == TEXTREC_OK && r.line == 2);
    CHECK(textrec_next(&r, &w) == TEXTREC_OK && w.length == 1 && *w.text == 'c');
    CHECK(textrec_next(&r, &w) == TEXTREC_END && textrec_line(&r) == TEXTREC_END);
}

// The scratch buffer is exactly long enough.
static void test_scratch(void)
{
    char *scratch = malloc(4);
    struct textrec r;
    struct textrec_word w;
    textrec_open(&r, "a b", 3, scratch);
    CHECK(textrec_line(&r) == TEXTREC_OK);
    CHECK(textrec_next(&r, &w) == TEXTREC_OK && textrec_next(&r, &w) == TEXTREC_OK);
    CHECK(!strcmp(w.text, "b"));
    free(scratch);
}

static size_t quote_into(char *out_, const char *word, size_t n)
{
    size_t need = textrec_quote(nullptr, 0, word, n);
    CHECK(textrec_quote(out_, need, word, n) == need);
    return need;
}

// Any bytes but newline go out and come back, alone or as a name and a value.
static void test_round_trip(void)
{
    static const char alphabet[] = {'a', ' ', '\t', '\r', '\'', '=', '#', '\0', '\\', (char)0xff};
    uint64_t seed = 1;
    for (int round = 0; round < 20000; round++) {
        char name[12], value[12], line[64], scratch[65];
        seed = seed * 6364136223846793005u + 1442695040888963407u;
        size_t nn = (seed >> 33) % sizeof name, nv = (seed >> 43) % sizeof value;
        for (size_t i = 0; i < sizeof name; i++) {
            seed = seed * 6364136223846793005u + 1442695040888963407u;
            name[i] = alphabet[(seed >> 33) % sizeof alphabet];
            value[i] = alphabet[(seed >> 45) % sizeof alphabet];
        }
        size_t n = quote_into(line, name, nn);
        line[n++] = '=';
        n += quote_into(line + n, value, nv);
        line[n++] = ' ';
        n += quote_into(line + n, value, nv);

        struct textrec r;
        struct textrec_word w;
        textrec_open(&r, line, n, scratch);
        CHECK(textrec_line(&r) == TEXTREC_OK);
        CHECK(textrec_next(&r, &w) == TEXTREC_OK);
        CHECK(w.split == nn && w.length == nn + 1 + nv);
        CHECK(!memcmp(w.text, name, nn) && !memcmp(w.text + nn + 1, value, nv));
        CHECK(textrec_next(&r, &w) == TEXTREC_OK);
        CHECK(w.length == nv && !memcmp(w.text, value, nv) && !textrec_has_value(&w));
        CHECK(textrec_next(&r, &w) == TEXTREC_END);
        if (vx_test_failures)
            return;
    }
    CHECK(textrec_quote(nullptr, 0, "a\nb", 3) == 0);
}

int main(void)
{
    test_lexing();
    test_scratch();
    test_round_trip();
    return TEST_RESULT();
}
