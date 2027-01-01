// SPDX-License-Identifier: BSD-2-Clause
// The record parser's fuzz target (M06-1 §7): what devmgr is handed is not
// trusted, and what passes the check is read as devmgr reads it.
#include <acpidev/acpidev.h>
#include <devrec/devrec.h>
#include <stdlib.h>
#include <string.h>

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size)
{
    uint64_t *answer = malloc(size ? size : 1); // aligned, and exactly its size
    memcpy(answer, input, size);
    // The magic and the length are the two words no mutation would find: half the
    // runs get them right, to reach the records.
    if (size >= sizeof(struct acpidev_header) && size % 2 == 0) {
        struct acpidev_header *h = (void *)answer;
        h->magic = ACPIDEV_MAGIC;
        h->bytes = (uint32_t)size;
    }
    if (acpidev_check(answer, size)) {
        const struct devrec_alloc alloc[2] = {{0, 0, 0x3f, {0x20000000, 0x4000000}},
                                              {0, 0x40, 0xff, {0x24000000, 0xc000000}}};
        struct devrec_host host[2];
        size_t hosts;
        (void)devrec_host_windows(answer, alloc, 2, 0, nullptr, 0, host, 2, &hosts);
        struct vx_range out[4];
        (void)devrec_known_excluded(answer, alloc, 2, 0, nullptr, 0, out, 4);
        unsigned sum = 0;
        const struct acpidev_record *r = nullptr;
        while ((r = acpidev_next(answer, r))) {
            sum += (unsigned)(strlen(r->path) + strlen(r->hid) + strlen(r->uid));
            for (unsigned i = 0; i < r->property_bytes; i++)
                sum += (unsigned char)acpidev_properties(r)[i];
        }
        static volatile unsigned keep;
        keep = sum;
    }
    free(answer);
    return 0;
}
