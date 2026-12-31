// SPDX-License-Identifier: BSD-2-Clause
// libFuzzer over the two-copy envelope and the manifest, which are read from
// files of fixed size (tools/fuzz-fat32.sh).
#include <stdlib.h>
#include <string.h>
#include <slot/slot.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    // The input is cut in two copies, each in a buffer of exactly its length.
    size_t n0 = size / 2, n1 = size - n0;
    uint8_t *a = malloc(n0 ? n0 : 1), *b = malloc(n1 ? n1 : 1);
    if (!a || !b)
        abort();
    if (n0)
        memcpy(a, data, n0);
    if (n1)
        memcpy(b, data + n0, n1);
    struct slot_envelope_pair pair;
    slot_envelope_pick(a, n0, b, n1, &pair);
    if (pair.target > 1 || (pair.empty && pair.target != 0))
        abort();
    if (!pair.empty) {
        // Read all of the body, so that the sanitizer sees it.
        volatile uint32_t sum = slot_crc32(pair.current.body, pair.current.length);
        (void)sum;
    }
    static struct manifest m;
    manifest_decode(a, n0, &m);
    free(a);
    free(b);
    return 0;
}
