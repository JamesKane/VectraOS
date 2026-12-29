// SPDX-License-Identifier: BSD-2-Clause
// The manifest parser's fuzz target. The input is up to eight manifests, split at
// the byte 0x1e; each is parsed, checked as a volume app, and those that parse
// are checked as a set. Beyond the sanitizers: an error names a line, and an
// accepted set's order has each service once, after all it uses.
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <manifest/manifest.h>

#define SET 8

static void require(bool ok)
{
    if (!ok)
        abort();
}

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size)
{
    static struct manifest store[SET];
    const struct manifest *set[SET];
    char *text[SET], *scratch[SET];
    size_t n = 0, held = 0, from = 0;
    while (from <= size && held < SET) {
        size_t to = from;
        while (to < size && input[to] != 0x1e)
            to++;
        // Exactly their sizes, so that one byte too far is seen.
        text[held] = malloc(to - from ? to - from : 1);
        scratch[held] = malloc(to - from + 1);
        memcpy(text[held], input + from, to - from);
        struct manifest_error error = {};
        if (manifest_parse(&store[n], "fuzz", text[held], to - from, scratch[held], &error)) {
            static const char *const granted[] = {"fs"};
            manifest_check_app(&store[n], "a", granted, 1, &error);
            set[n] = &store[n];
            n++;
        } else {
            require(error.line && *error.message);
        }
        held++;
        from = to + 1;
    }
    static const char *const builtins[] = {"env", "proc"};
    static const char *const remote[] = {"log"};
    static const struct manifest_world world = {
        .builtins = builtins, .builtin_count = 2, .remote = remote, .remote_count = 1};
    uint16_t order[SET];
    struct manifest_error error = {};
    if (manifest_set_check(set, n, &world, order, &error)) {
        unsigned seen = 0;
        for (size_t i = 0; i < n; i++) {
            require(order[i] < n && !(seen >> order[i] & 1));
            const struct manifest *m = set[order[i]];
            for (unsigned k = 0; k < m->wire_count; k++) {
                int at = manifest_set_find(set, n, m->wires[k].service);
                require(at < 0 || seen >> at & 1);
            }
            seen |= 1u << order[i];
        }
    } else {
        require(error.line && *error.message);
    }
    for (size_t i = 0; i < held; i++) {
        free(text[i]);
        free(scratch[i]);
    }
    return 0;
}
