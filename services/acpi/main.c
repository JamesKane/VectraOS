// SPDX-License-Identifier: BSD-2-Clause
// acpid (M06-1): the firmware's definition blocks in, the records of the devices
// they describe out. devmgr starts it with two pieces of memory and waits for it
// to end; it has no lease, so nothing it runs reaches hardware.
//
//   "tables"  read only: u32 bytes of the whole, u32 tables left out, then each
//             table (its length at offset 4), 8-aligned, the DSDT first.
//   "answer"  ACPIDEV_BYTES, for <acpidev/acpidev.h>.
#include <acpidev/acpidev.h>
#include <aml/aml.h>
#include <drv/drv.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define KEEP (3u << 20)
#define TEMP (1u << 20)
#define TABLES_MAX (2u << 20)

static void say(void *ctx, const char *line)
{
    (void)ctx;
    vx_print("acpid: %s", line);
}

static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        (void)vx_signal_wait(never, 1, drv_now() + us * UINT64_C(1000), 0, &bits);
    vx_close(&never);
}

// The grant called name, mapped.
static uint8_t *granted(const char *name, uint64_t length, uint32_t access)
{
    struct vx_startup_entry e;
    for (unsigned i = 0; vx_startup_entry(i, &e); i++) {
        const char *has = e.type == VX_START_DEVICE ? vx_startup_name(e.arg) : nullptr;
        uint64_t at = 0;
        if (has && !strcmp(has, name))
            return vx_map(vx_self(), e.handle, 0, length, 0, access, &at) == VX_OK
                       ? (uint8_t *)(uintptr_t)at
                       : nullptr;
    }
    return nullptr;
}

int vx_main(void)
{
    uint64_t length = 0;
    for (const char *s = vx_arg(1); s && *s >= '0' && *s <= '9'; s++)
        length = length * 10 + (uint64_t)(*s - '0');
#if VX_DEBUG
    // The boot scenarios of its own death and of its never ending.
    if (vx_arg(2) && !strcmp(vx_arg(2), "die"))
        vx_exits(1, "acpid: told to die");
    while (vx_arg(2) && !strcmp(vx_arg(2), "hang"))
        sleep_us(nullptr, 1000000);
#endif
    if (length < 8 || length > TABLES_MAX + VX_PAGE_SIZE || length % VX_PAGE_SIZE)
        vx_exits(1, "acpid: no size of the tables");
    const uint8_t *tables = granted("tables", length, VX_MAP_READ);
    uint8_t *answer = granted("answer", ACPIDEV_BYTES, VX_MAP_READ | VX_MAP_WRITE);
    uint8_t *keep = vx_alloc(KEEP), *temp = vx_alloc(TEMP);
    if (!tables || !answer || !keep || !temp)
        vx_exits(1, "acpid: no memory");
    const struct aml_host host = {.sleep_us = sleep_us, .log = say};
    struct aml *a = aml_new(&host, keep, KEEP, temp, TEMP);
    if (!a)
        vx_exits(1, "acpid: no interpreter");
    uint32_t bytes, left_out;
    memcpy(&bytes, tables, 4);
    memcpy(&left_out, tables + 4, 4);
    bool loaded = !left_out && bytes <= length;
    unsigned count = 0;
    for (size_t at = 8; bytes <= length && at + 36 <= bytes; count++) {
        uint32_t n;
        memcpy(&n, tables + at + 4, 4);
        if (n < 36 || n > bytes - at) {
            loaded = false;
            break;
        }
        enum aml_error error = aml_load(a, tables + at, n);
        if (error != AML_OK) {
            vx_print("acpid: table %u stopped: %d", count, error);
            loaded = false;
        }
        at += ((size_t)n + 7) & ~(size_t)7;
    }
    if (aml_first_skip(a) != AML_OK)
        vx_print("acpid: a term was skipped: %d", aml_first_skip(a));
    size_t n = acpidev_gather(a, loaded && count, answer, ACPIDEV_BYTES);
    const struct acpidev_header *h = (const void *)answer;
    vx_print("acpid: %u tables, %u devices, %zu bytes, flags %x", count, n ? h->count : 0, n,
             n ? h->flags : 0);
    return n ? 0 : 1;
}
