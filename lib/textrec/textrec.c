// SPDX-License-Identifier: BSD-2-Clause
#include <stdint.h>
#include <textrec/textrec.h>

static bool is_space(char c)
{
    return c == ' ' || c == '\t' || c == '\r';
}

void textrec_open(struct textrec *r, const char *text, size_t length, char *scratch)
{
    *r = (struct textrec){
        .text = text, .length = length, .scratch = scratch, .next_line = 1, .in_line = false};
}

// Skips spaces and a comment. False at the end of the line or of the text.
static bool to_word(struct textrec *r)
{
    while (r->at < r->length && is_space(r->text[r->at]))
        r->at++;
    if (r->at < r->length && r->text[r->at] == '#') {
        while (r->at < r->length && r->text[r->at] != '\n')
            r->at++;
    }
    return r->at < r->length && r->text[r->at] != '\n';
}

enum textrec_status textrec_line(struct textrec *r)
{
    if (r->in_line) {
        // The rest of the line, whatever it holds: a quote cannot cross it.
        while (r->at < r->length && r->text[r->at] != '\n')
            r->at++;
    }
    r->in_line = false;
    while (r->at < r->length) {
        if (r->text[r->at] == '\n') {
            r->at++;
            r->next_line++;
            continue;
        }
        bool indented = r->text[r->at] == ' ' || r->text[r->at] == '\t';
        if (to_word(r)) {
            r->line = r->next_line;
            r->indented = indented;
            r->in_line = true;
            return TEXTREC_OK;
        }
    }
    return TEXTREC_END;
}

enum textrec_status textrec_next(struct textrec *r, struct textrec_word *word)
{
    if (!r->in_line || !to_word(r))
        return TEXTREC_END;
    char *out = r->scratch + r->used;
    size_t n = 0, split = SIZE_MAX;
    bool quoted = false;
    while (r->at < r->length) {
        char c = r->text[r->at];
        if (c == '\n' || (!quoted && is_space(c)))
            break;
        r->at++;
        if (c == '\'') {
            if (quoted && r->at < r->length && r->text[r->at] == '\'') {
                out[n++] = '\'';
                r->at++;
            } else {
                quoted = !quoted;
            }
            continue;
        }
        if (c == '=' && !quoted && split == SIZE_MAX)
            split = n;
        out[n++] = c;
    }
    if (quoted)
        return TEXTREC_UNTERMINATED;
    // Words are separated in the source by at least the byte the NUL takes, but
    // for the last: hence length + 1.
    out[n] = '\0';
    r->used += n + 1;
    *word = (struct textrec_word){out, n, split == SIZE_MAX ? n : split};
    return TEXTREC_OK;
}

static void put(char *out, size_t size, size_t *n, char c)
{
    if (*n < size)
        out[*n] = c;
    ++*n;
}

size_t textrec_quote(char *out, size_t size, const char *word, size_t length)
{
    bool quote = !length || word[0] == '#';
    for (size_t i = 0; i < length; i++) {
        if (word[i] == '\n')
            return 0;
        quote = quote || is_space(word[i]) || word[i] == '\'' || word[i] == '=';
    }
    size_t n = 0;
    if (quote)
        put(out, size, &n, '\'');
    for (size_t i = 0; i < length; i++) {
        if (word[i] == '\'')
            put(out, size, &n, '\'');
        put(out, size, &n, word[i]);
    }
    if (quote)
        put(out, size, &n, '\'');
    return n;
}
