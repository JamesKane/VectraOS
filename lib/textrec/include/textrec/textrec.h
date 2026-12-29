// SPDX-License-Identifier: BSD-2-Clause
// The one lexer for text records: manifests, rules, ndb (system §15). Bytes,
// lines, words split on space, tab and CR; '#' starts a comment at the start of a
// word; rc quoting, '...' with '' for a quote, in any word. It allocates nothing
// and leaves the source alone, so a file may be mapped read-only.
#pragma once
#include <stddef.h>

enum textrec_status {
    TEXTREC_OK,
    TEXTREC_END,          // no more lines, or no more words on this one
    TEXTREC_UNTERMINATED, // a quote left open at the end of its line
};

struct textrec {
    const char *text;
    size_t length, at;
    char *scratch;
    size_t used;
    unsigned line; // of the last line textrec_line gave, from 1
    bool indented; // that line begins with space or tab: it continues an entry
    unsigned next_line;
    bool in_line;
};

// A word without its quotes, NUL-terminated in the scratch buffer. It may hold
// NUL bytes of its own, so length says where it ends.
struct textrec_word {
    const char *text;
    size_t length;
    // The offset of the first '=' outside quotes, or length if there is none:
    // text[0..split) is the name and what follows split the value.
    size_t split;
};

// scratch must hold length + 1 bytes. Words live as long as it does.
void textrec_open(struct textrec *r, const char *text, size_t length, char *scratch);
// Moves to the next line that has a word, skipping what is left of this one.
enum textrec_status textrec_line(struct textrec *r);
enum textrec_status textrec_next(struct textrec *r, struct textrec_word *word);

static inline bool textrec_has_value(const struct textrec_word *w)
{
    return w->split < w->length;
}

// Writes word so that textrec_next reads it back, quoted if it has to be. Writes
// at most size bytes, adds no NUL and returns the length needed. A newline cannot
// be written: then it returns 0, and no word needs 0 bytes (empty is '').
// A name=value pair is the name, '=' and the value, each written this way.
size_t textrec_quote(char *out, size_t size, const char *word, size_t length);
