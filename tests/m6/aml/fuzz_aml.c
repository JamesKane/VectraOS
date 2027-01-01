// SPDX-License-Identifier: BSD-2-Clause
// The AML interpreter's fuzz target (M06-1 §7): the input is a definition block,
// loaded, then walked as acpid walks it. Beyond the sanitizers: the answer is one
// devmgr would accept.
#include <acpidev/acpidev.h>
#include <aml/aml.h>
#include <stdlib.h>
#include <string.h>

#define KEEP (3u << 20)
#define TEMP (1u << 20)

// Reads succeed, so that what is behind them is reached too.
static bool read_any(void *ctx, uint8_t space, uint64_t address, unsigned width, uint64_t *out)
{
    (void)ctx;
    (void)space;
    (void)width;
    *out = address;
    return true;
}

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size)
{
    static uint8_t *keep, *temp, answer[ACPIDEV_BYTES];
    if (!keep) {
        keep = malloc(KEEP);
        temp = malloc(TEMP);
    }
    // Exactly its size, so that one byte too far is seen.
    uint8_t *table = malloc(size ? size : 1);
    memcpy(table, input, size);
    const struct aml_host host = {.read = read_any};
    struct aml *a = aml_new(&host, keep, KEEP, temp, TEMP);
    bool loaded = aml_load(a, table, size) == AML_OK;
    size_t n = acpidev_gather(a, loaded, answer, sizeof answer);
    if (!acpidev_check(answer, n))
        abort();
    free(table);
    return 0;
}
