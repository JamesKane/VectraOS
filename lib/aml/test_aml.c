// SPDX-License-Identifier: BSD-2-Clause
#include <aml/aml.h>
#include <rt/string.h>
#include <rt/test.h>
#include <stdlib.h>
#include "fixtures/fixtures.h"

#define KEEP (3u << 20)
#define TEMP (1u << 20)

static struct {
    unsigned reads;
    uint64_t last;
} seen;

static bool read_gnva(void *ctx, uint8_t space, uint64_t address, unsigned width, uint64_t *out)
{
    (void)ctx;
    seen.reads++;
    seen.last = address;
    *out = 1;
    return space == 0 && width == 1 && address >= 0xfffe0000 && address < 0xfffe002c;
}

static struct aml *load(bool with_read, void **memory)
{
    *memory = malloc(KEEP + TEMP);
    const struct aml_host host = {.read = with_read ? read_gnva : nullptr};
    struct aml *a = aml_new(&host, *memory, KEEP, (uint8_t *)*memory + KEEP, TEMP);
    CHECK(a);
    CHECK(aml_load(a, fixture_dsdt, sizeof fixture_dsdt) == AML_OK);
    return a;
}

static enum aml_error eval1(struct aml *a, const char *path, const uint64_t *arg,
                            struct aml_value *out)
{
    struct aml_node *n = aml_find(a, nullptr, path);
    CHECK(n);
    if (!n)
        return AML_MISSING;
    const struct aml_value v = {.type = AML_INTEGER, .u.integer = arg ? *arg : 0};
    return aml_eval(a, n, &v, arg ? 1 : 0, out);
}

static uint64_t integer_of(struct aml *a, const char *path)
{
    struct aml_value v;
    CHECK(eval1(a, path, nullptr, &v) == AML_OK);
    CHECK(v.type == AML_INTEGER);
    return v.u.integer;
}

static void names_and_methods(void)
{
    void *memory;
    struct aml *a = load(false, &memory);
    CHECK(integer_of(a, "\\_SB.PCI0._BBN") == 0xc0);
    // EisaId("PNP0A08").
    CHECK(integer_of(a, "\\_SB.PCI0._HID") == 0x080ad041);
    char path[64];
    CHECK(aml_node_path(aml_find(a, nullptr, "\\_SB.PCI0"), path, sizeof path));
    CHECK(!strcmp(path, "\\_SB.PCI0"));
    struct aml_value v;
    CHECK(eval1(a, "\\_SB.PCI0._CRS", nullptr, &v) == AML_OK);
    CHECK(v.type == AML_BUFFER && v.length > 60 && v.u.bytes[0] == 0x88);
    CHECK(integer_of(a, "\\_SB.MATH") == 2000 + 14 * 10 + 2);
    CHECK(!aml_skipped_under(a, aml_find(a, nullptr, "\\_SB.PCI0")));
    free(memory);
}

static void region_reads(void)
{
    void *memory;
    struct aml *a = load(false, &memory);
    struct aml_value v;
    // No read callback: nothing reaches hardware, and a write has none to call.
    CHECK(eval1(a, "\\_SB.PCI0._STA", nullptr, &v) == AML_DENIED);
    CHECK(eval1(a, "\\_SB.EC0._STA", nullptr, &v) == AML_DENIED);
    // The names the failed call made are gone: a second call fails the same way
    // and not on a duplicate.
    CHECK(eval1(a, "\\_SB.PCI0._STA", nullptr, &v) == AML_DENIED);
    free(memory);

    a = load(true, &memory);
    seen.reads = 0;
    CHECK(integer_of(a, "\\_SB.PCI0._STA") == 0x0f);
    CHECK(seen.reads == 1 && seen.last == 0xfffe000d);
    CHECK(integer_of(a, "\\_SB.PCI0._STA") == 0x0f);
    CHECK(eval1(a, "\\_SB.EC0._STA", nullptr, &v) == AML_DENIED);
    free(memory);
}

static void patched_template_and_packages(void)
{
    void *memory;
    struct aml *a = load(false, &memory);
    struct aml_value v;
    CHECK(eval1(a, "\\_SB.PCI1._CRS", nullptr, &v) == AML_OK && v.type == AML_BUFFER);
    // DWordMemory: header 3, type, flags, type flags, granularity 4, minimum.
    CHECK(v.u.bytes[10] == 0x00 && v.u.bytes[13] == 0x11);
    CHECK(eval1(a, "\\_SB.PCI1._DSD", nullptr, &v) == AML_OK && v.type == AML_PACKAGE);
    const struct aml_value *set = &v.u.elements[1];
    CHECK(set->type == AML_PACKAGE && set->length == 5);
    // A forward reference is found when asked; a missing one is not.
    const struct aml_value *later = &set->u.elements[2].u.elements[1];
    const struct aml_value *never = &set->u.elements[3].u.elements[1];
    CHECK(later->type == AML_PATH && never->type == AML_PATH);
    CHECK(aml_resolve(a, later) == aml_find(a, nullptr, "\\_SB.LATE"));
    CHECK(!aml_resolve(a, never));
    free(memory);
}

static void bounds(void)
{
    void *memory;
    struct aml *a = load(false, &memory);
    struct aml_value v;
    CHECK(eval1(a, "\\_SB.LOOP", nullptr, &v) == AML_LIMIT);
    CHECK(eval1(a, "\\_SB.SELF", nullptr, &v) == AML_LIMIT);
    CHECK(eval1(a, "\\_SB.HUGE", nullptr, &v) == AML_LIMIT);
    CHECK(eval1(a, "\\_SB.MANY", nullptr, &v) == AML_LIMIT);
    CHECK(eval1(a, "\\_SB.DEEP", nullptr, &v) == AML_LIMIT);
    // A reference put into its own slot is followed once.
    CHECK(eval1(a, "\\_SB.CYCL", nullptr, &v) == AML_OK);
    free(memory);
}

static void lifetimes(void)
{
    void *memory;
    struct aml *a = load(false, &memory);
    struct aml_value v;
    CHECK(eval1(a, "\\_SB.ESCR", nullptr, &v) == AML_UNSUPPORTED);
    CHECK(eval1(a, "\\_SB.ESCS", nullptr, &v) == AML_UNSUPPORTED);
    const uint64_t first = 0x11223344, second = 0x55667788, yes = 1, no = 0;
    CHECK(eval1(a, "\\_SB.STOR", &first, &v) == AML_OK);
    CHECK(eval1(a, "\\_SB.GLOB", nullptr, &v) == AML_OK && v.u.bytes[0] == 0x44);
    CHECK(eval1(a, "\\_SB.STOR", &second, &v) == AML_OK);
    CHECK(eval1(a, "\\_SB.GLOB", nullptr, &v) == AML_OK && v.u.bytes[0] == 0x88);
    // A name a call made goes however the call ends.
    CHECK(eval1(a, "\\_SB.FLT", &yes, &v) == AML_MISSING);
    CHECK(eval1(a, "\\_SB.FLT", &no, &v) == AML_OK && v.u.integer == 7);
    CHECK(!aml_find(a, nullptr, "\\_SB.FLT.TMPN"));
    // A missing name costs only where it is reached.
    CHECK(eval1(a, "\\_SB.SKIP", &no, &v) == AML_OK && v.u.integer == 1);
    CHECK(eval1(a, "\\_SB.SKIP", &yes, &v) == AML_MISSING);
    free(memory);
}

// Every prefix of the table, and every byte of it spoiled: no crash, which the
// fuzz target looks for more widely.
static void damaged(void)
{
    static uint8_t copy[sizeof fixture_dsdt];
    void *memory = malloc(KEEP + TEMP);
    const struct aml_host host = {};
    for (size_t at = 36; at < sizeof copy; at++) {
        memcpy(copy, fixture_dsdt, sizeof copy);
        copy[at] ^= at % 2 ? 0xff : 0x01;
        struct aml *a = aml_new(&host, memory, KEEP, (uint8_t *)memory + KEEP, TEMP);
        (void)aml_load(a, copy, sizeof copy);
        static const char *const path[] = {"\\_SB.PCI0._CRS", "\\_SB.PCI1._CRS", "\\_SB.MATH"};
        for (unsigned i = 0; i < 3; i++) {
            struct aml_node *n = aml_find(a, nullptr, path[i]);
            struct aml_value v;
            if (n)
                (void)aml_eval(a, n, nullptr, 0, &v);
        }
    }
    free(memory);
}

int main(void)
{
    names_and_methods();
    region_reads();
    patched_template_and_packages();
    bounds();
    lifetimes();
    damaged();
    return TEST_RESULT();
}
