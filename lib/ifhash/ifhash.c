// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <ifhash/ifhash.h>

static void add(struct sha256 *s, const void *data, size_t length)
{
    uint8_t prefix[4] = {(uint8_t)length, (uint8_t)(length >> 8), (uint8_t)(length >> 16),
                         (uint8_t)(length >> 24)};
    sha256_update(s, prefix, sizeof prefix);
    sha256_update(s, data, length);
}

void ifhash_header(struct sha256 *s, const char *path, const char *source, size_t length,
                   char *scratch, ifhash_include_fn *include, void *ctx)
{
    add(s, path, strlen(path));
    struct pp_lexer l;
    pp_open(&l, source, length, scratch);
    for (struct pp_token t = pp_next(&l); t.kind != PP_EOF; t = pp_next(&l)) {
        uint8_t tag[2] = {(uint8_t)t.kind, (uint8_t)(t.in_directive && t.space_before)};
        sha256_update(s, tag, sizeof tag);
        add(s, t.text, t.length);
        if (t.kind == PP_HEADER && include && t.length >= 2)
            include(ctx, t.text + 1, t.length - 2, t.text[0] == '"');
    }
}

void ifhash_dependency(struct sha256 *s, const char *name, const uint8_t hash[32])
{
    add(s, name, strlen(name));
    add(s, hash, 32);
}
