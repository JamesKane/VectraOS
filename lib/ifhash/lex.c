// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <ifhash/ifhash.h>

void pp_open(struct pp_lexer *l, const char *source, size_t length, char *scratch)
{
    size_t out = 0;
    for (size_t i = 0; i < length; i++) {
        if (source[i] == '\\' && i + 1 < length && source[i + 1] == '\n') {
            i++;
            continue;
        }
        if (source[i] == '\\' && i + 2 < length && source[i + 1] == '\r' && source[i + 2] == '\n') {
            i += 2;
            continue;
        }
        scratch[out++] = source[i];
    }
    *l = (struct pp_lexer){.text = scratch, .length = out, .line = 1, .line_start = true};
}

static char peek(const struct pp_lexer *l, size_t ahead)
{
    return l->at + ahead < l->length ? l->text[l->at + ahead] : '\0';
}

static bool is_digit(char c)
{
    return c >= '0' && c <= '9';
}

static bool is_word(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || is_digit(c) || c == '_' ||
           c == '$' || (unsigned char)c >= 0x80;
}

// Consumes a quoted literal from its opening quote.
static void quoted(struct pp_lexer *l, char close)
{
    l->at++;
    while (l->at < l->length && l->text[l->at] != '\n') {
        char c = l->text[l->at++];
        if (c == close)
            return;
        if (c == '\\' && l->at < l->length)
            l->at++;
    }
}

static size_t punctuator(const struct pp_lexer *l)
{
    static const char *const long_ones[] = {"%:%:", "...", "<<=", ">>=", "->", "++", "--", "<<",
                                            ">>",   "<=",  ">=",  "==",  "!=", "&&", "||", "*=",
                                            "/=",   "%=",  "+=",  "-=",  "&=", "^=", "|=", "##",
                                            "::",   "<:",  ":>",  "<%",  "%>", "%:"};
    for (size_t i = 0; i < sizeof long_ones / sizeof *long_ones; i++) {
        size_t n = strlen(long_ones[i]);
        if (l->length - l->at >= n && !memcmp(l->text + l->at, long_ones[i], n))
            return n;
    }
    return 1;
}

struct pp_token pp_next(struct pp_lexer *l)
{
    bool space = false;
    for (;;) {
        char c = peek(l, 0);
        if (l->at >= l->length) {
            if (l->in_directive) {
                l->in_directive = false;
                return (struct pp_token){PP_END_DIRECTIVE, "", 0, l->line, true, false};
            }
            return (struct pp_token){PP_EOF, "", 0, l->line, false, false};
        }
        if (c == '\n') {
            unsigned line = l->line++;
            l->at++;
            l->line_start = true;
            l->include_state = 0;
            if (l->in_directive) {
                l->in_directive = false;
                return (struct pp_token){PP_END_DIRECTIVE, "", 0, line, true, false};
            }
        } else if (c == ' ' || c == '\t' || c == '\r' || c == '\f' || c == '\v') {
            l->at++;
        } else if (c == '/' && peek(l, 1) == '/') {
            while (l->at < l->length && l->text[l->at] != '\n')
                l->at++;
        } else if (c == '/' && peek(l, 1) == '*') {
            // A comment is one space, even over several lines.
            l->at += 2;
            while (l->at < l->length && !(l->text[l->at] == '*' && peek(l, 1) == '/'))
                l->line += l->text[l->at++] == '\n';
            l->at = l->at + 2 < l->length ? l->at + 2 : l->length;
        } else {
            break;
        }
        space = true;
    }

    size_t start = l->at;
    char c = l->text[l->at];
    enum pp_kind kind = PP_PUNCTUATOR;
    bool first_on_line = l->line_start;
    l->line_start = false;

    if (l->include_state == 2 && (c == '<' || c == '"')) {
        quoted(l, c == '<' ? '>' : '"');
        kind = PP_HEADER;
    } else if (is_digit(c) || (c == '.' && is_digit(peek(l, 1)))) {
        kind = PP_NUMBER;
        while (l->at < l->length) {
            char d = l->text[l->at];
            if ((d == 'e' || d == 'E' || d == 'p' || d == 'P') &&
                (peek(l, 1) == '+' || peek(l, 1) == '-'))
                l->at += 2;
            else if (is_word(d) || d == '.' || (d == '\'' && is_word(peek(l, 1))))
                l->at++;
            else
                break;
        }
    } else if (is_word(c)) {
        kind = PP_IDENTIFIER;
        while (l->at < l->length && is_word(l->text[l->at]))
            l->at++;
        size_t n = l->at - start;
        const char *p = l->text + start;
        bool prefix = (n == 1 && (*p == 'u' || *p == 'U' || *p == 'L')) ||
                      (n == 2 && p[0] == 'u' && p[1] == '8');
        char q = peek(l, 0);
        if (prefix && (q == '"' || q == '\'')) {
            quoted(l, q);
            kind = q == '"' ? PP_STRING : PP_CHARACTER;
        }
    } else if (c == '"' || c == '\'') {
        quoted(l, c);
        kind = c == '"' ? PP_STRING : PP_CHARACTER;
    } else {
        l->at += punctuator(l);
    }

    struct pp_token t = {kind, l->text + start, l->at - start, l->line, false, space};
    if (first_on_line && kind == PP_PUNCTUATOR && t.length == 1 && c == '#') {
        l->in_directive = true;
        l->include_state = 1;
    } else if (l->include_state == 1 && kind == PP_IDENTIFIER && t.length == 7 &&
               !memcmp(t.text, "include", 7)) {
        l->include_state = 2;
    } else {
        l->include_state = 0;
    }
    t.in_directive = l->in_directive;
    return t;
}
