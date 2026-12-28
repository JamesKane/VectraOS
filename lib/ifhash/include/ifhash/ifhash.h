// SPDX-License-Identifier: BSD-2-Clause
// A C tokeniser and the interface hash over public headers (M00-1 §3.7).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <sha256/sha256.h>

enum pp_kind {
    PP_EOF,
    PP_IDENTIFIER,
    PP_NUMBER,
    PP_STRING,
    PP_CHARACTER,
    PP_HEADER, // <...> or "..." after #include
    PP_PUNCTUATOR,
    PP_END_DIRECTIVE,
};

struct pp_token {
    enum pp_kind kind;
    const char *text;
    size_t length;
    unsigned line;
    bool in_directive;
    bool space_before;
};

struct pp_lexer {
    char *text; // the source with line splices removed
    size_t length;
    size_t at;
    unsigned line;
    unsigned pending_lines; // splices to add back at the next newline
    bool line_start;
    bool in_directive;
    int include_state; // 1 after '#', 2 after '# include'
};

// scratch must hold length bytes and outlive the lexer.
void pp_open(struct pp_lexer *l, const char *source, size_t length, char *scratch);
struct pp_token pp_next(struct pp_lexer *l);

// Called for each #include; name is without the brackets or quotes.
typedef void ifhash_include_fn(void *ctx, const char *name, size_t length, bool quoted);

// Adds one public header to the hash. path is relative to include/.
void ifhash_header(struct sha256 *s, const char *path, const char *source, size_t length,
                   char *scratch, ifhash_include_fn *include, void *ctx);

// Adds a dependency whose headers the public headers include.
void ifhash_dependency(struct sha256 *s, const char *name, const uint8_t hash[32]);
