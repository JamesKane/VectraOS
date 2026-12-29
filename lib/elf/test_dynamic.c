// SPDX-License-Identifier: BSD-2-Clause
// The dynamic loader's reader (system §11.3): one crafted image for each
// refusal, then a mutation fuzzer over it and over elf_open (M03 exit
// criterion). Built with -DVX_LIBFUZZER and -fsanitize=fuzzer the same
// exercise is a libFuzzer target, to be seeded with built images:
//
//   clang -std=c23 -g -O1 -DVX_LIBFUZZER -fsanitize=fuzzer,address,undefined
//     -Ilib/elf/include -Ilib/rt/include -Ilib/rt/host lib/elf/test_dynamic.c
//     lib/elf/elf.c lib/elf/dynamic.c -o /tmp/fuzz_elf && /tmp/fuzz_elf corpus/
#include <stdlib.h>
#include <string.h>
#include <elf/dynamic.h>
#include <rt/test.h>

#define LIMIT (UINT64_C(1) << 22)

static volatile uint64_t sink;

static void text(const char *s)
{
    sink += strlen(s);
}

// Everything ld and the launcher read after a file was accepted.
static void exercise(const uint8_t *data, size_t size, uint16_t machine)
{
    static struct elf_image e;
    if (elf_image_open(&e, data, size, machine, LIMIT) == ELF_OK) {
        text(e.stamp_arch);
        text(e.stamp);
        for (unsigned i = 0; i < e.segment_count; i++) {
            for (uint64_t k = 0; k < e.segment[i].file_size; k += 512)
                sink += data[e.segment[i].offset + k];
            if (e.segment[i].file_size)
                sink += data[e.segment[i].offset + e.segment[i].file_size - 1];
        }
        for (uint32_t i = 0; i < e.symbol_count; i++) {
            struct elf_symbol s;
            elf_symbol(&e, i, &s);
            text(s.name);
            sink += elf_export(&e, s.name);
        }
        sink += elf_export(&e, "not there");
        for (uint32_t i = 0; i < e.rela_count + e.jmprel_count; i++) {
            struct elf_reloc r;
            elf_reloc(&e, i, &r);
            sink += r.address + r.symbol;
        }
        for (uint32_t i = 0; i < e.needed_count; i++)
            text(elf_needed(&e, i));
        for (int needs = 0; needs < 2; needs++) {
            uint64_t at = 0;
            const char *name;
            const uint8_t *hash;
            while (elf_interface(&e, needs, &at, &name, &hash)) {
                text(name);
                sink += hash[0] + hash[ELF_HASH_SIZE - 1];
            }
        }
    }

    struct elf s;
    if (elf_open(&s, data, size, machine, LIMIT) == ELF_OK) {
        uint8_t *loaded = malloc(s.memory_size ? s.memory_size : 1);
        sink += elf_load(&s, loaded, 0x40000000);
        free(loaded);
        struct elf_tls tls;
        sink += elf_tls(&s, &tls);
        sink += elf_check_symbols(&s);
        struct elf_segment segment;
        for (unsigned i = 0; elf_segment(&s, i, &segment); i++)
            sink += segment.size;
    }
}

// In a buffer of its own, so that a read past the end is seen.
static void one_input(const uint8_t *data, size_t size)
{
    uint8_t *copy = malloc(size ? size : 1);
    memcpy(copy, data, size);
    exercise(copy, size, ELF_ARM64);
    exercise(copy, size, ELF_AMD64);
    free(copy);
}

#ifdef VX_LIBFUZZER

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    one_input(data, size);
    return 0;
}

#else

// A small shared object with one of everything.
enum {
    SIZE = 0x3000,
    PHDR = 0x40,
    INTERP = 0x240,
    NOTES = 0x280,
    SYMTAB = 0x400,
    STRTAB = 0x500,
    HASH = 0x580,
    RELA = 0x600,
    DYNAMIC = 0x2000,
    GOT = 0x2200,
    INIT = 0x2300,
    HEADERS = 9,
};

static void put(uint8_t *p, uint64_t value, int bytes)
{
    for (int i = 0; i < bytes; i++)
        p[i] = (uint8_t)(value >> (8 * i));
}

static void header(uint8_t *f, int i, uint32_t type, uint32_t flags, uint64_t at, uint64_t file,
                   uint64_t memory)
{
    uint8_t *p = f + PHDR + 56 * i;
    put(p, type, 4);
    put(p + 4, flags, 4);
    put(p + 8, at, 8);
    put(p + 16, at, 8);
    put(p + 32, file, 8);
    put(p + 40, memory, 8);
    put(p + 48, 8, 8);
}

static size_t note(uint8_t *p, uint32_t type, const void *desc, size_t size)
{
    put(p, 9, 4);
    put(p + 4, size, 4);
    put(p + 8, type, 4);
    memcpy(p + 12, "VectraOS", 9);
    memcpy(p + 24, desc, size);
    return 24 + (size + 3) / 4 * 4;
}

static void symbol(uint8_t *f, int i, uint32_t name, uint8_t info, uint16_t section, uint64_t value)
{
    uint8_t *p = f + SYMTAB + 24 * i;
    put(p, name, 4);
    p[4] = info;
    put(p + 6, section, 2);
    put(p + 8, value, 8);
}

static void reloc(uint8_t *f, int i, uint64_t at, uint32_t type, uint32_t symbol_index,
                  uint64_t addend)
{
    uint8_t *p = f + RELA + 24 * i;
    put(p, at, 8);
    put(p + 8, (uint64_t)symbol_index << 32 | type, 8);
    put(p + 16, addend, 8);
}

static void tag(uint8_t *f, int i, uint64_t tag_value, uint64_t value)
{
    put(f + DYNAMIC + 16 * i, tag_value, 8);
    put(f + DYNAMIC + 16 * i + 8, value, 8);
}

static void good(uint8_t *f)
{
    memset(f, 0, SIZE);
    memcpy(f, "\177ELF\2\1\1", 7);
    put(f + 16, 3, 2);
    put(f + 18, ELF_ARM64, 2);
    put(f + 24, 0x1000, 8);
    put(f + 32, PHDR, 8);
    put(f + 54, 56, 2);
    put(f + 56, HEADERS, 2);

    uint8_t stamp[] = "arm64\0debug\0clang\0001234";
    uint8_t needs[4 + 32] = "urt";
    size_t n = note(f + NOTES, 1, stamp, sizeof stamp);
    n += note(f + NOTES + n, 3, needs, sizeof needs);

    header(f, 0, 1, 4, 0, 0x800, 0x800);       // read-only
    header(f, 1, 1, 5, 0x1000, 0x100, 0x100);  // code
    header(f, 2, 1, 6, 0x2000, 0x400, 0x1000); // data
    header(f, 3, 3, 4, INTERP, 8, 8);
    header(f, 4, 4, 4, NOTES, n, n);
    header(f, 5, 2, 6, DYNAMIC, 0x100, 0x100);
    header(f, 6, 7, 4, 0x2380, 8, 16);                  // TLS
    header(f, 7, 0x6474e552, 4, 0x2000, 0x400, 0x1000); // RELRO
    header(f, 8, 0x6474e551, 6, 0, 0, 0);               // stack
    memcpy(f + INTERP, "/lib/ld", 8);

    memcpy(f + STRTAB, "\0import\0export\0tls\0liburt.so", 28);
    symbol(f, 1, 1, 0x10, 0, 0);      // import
    symbol(f, 2, 8, 0x12, 7, 0x1000); // export
    symbol(f, 3, 15, 0x16, 9, 0);     // tls
    put(f + HASH, 1, 4);
    put(f + HASH + 4, 4, 4);
    put(f + HASH + 8, 3, 4); // bucket -> 3 -> 2 -> 1
    put(f + HASH + 12 + 4 * 2, 1, 4);
    put(f + HASH + 12 + 4 * 3, 2, 4);

    reloc(f, 0, GOT, 1027, 0, 0x1000);
    reloc(f, 1, GOT + 8, 1025, 1, 0);
    reloc(f, 2, GOT + 16, 1031, 3, 0);
    reloc(f, 3, GOT + 32, 1030, 0, 4);
    reloc(f, 4, INIT, 1027, 0, 0x1000);

    int t = 0;
    tag(f, t++, 1, 19); // NEEDED liburt.so
    tag(f, t++, 5, STRTAB);
    tag(f, t++, 10, 32);
    tag(f, t++, 6, SYMTAB);
    tag(f, t++, 11, 24);
    tag(f, t++, 4, HASH);
    tag(f, t++, 7, RELA);
    tag(f, t++, 8, 24 * 5);
    tag(f, t++, 9, 24);
    tag(f, t++, 25, INIT);
    tag(f, t++, 27, 8);
    tag(f, t++, 30, 8);
}

static enum elf_error open_it(const uint8_t *f, size_t size)
{
    static struct elf_image e;
    return elf_image_open(&e, f, size, ELF_ARM64, LIMIT);
}

#define EXPECT(change, want)                                                                       \
    do {                                                                                           \
        good(f);                                                                                   \
        change;                                                                                    \
        CHECK(open_it(f, SIZE) == (want));                                                         \
    } while (0)

static void refusals(void)
{
    static uint8_t f[SIZE];
    static struct elf_image e;
    good(f);
    CHECK(elf_image_open(&e, f, SIZE, ELF_ARM64, LIMIT) == ELF_OK);
    CHECK(e.program && e.needed_count == 1 && !strcmp(elf_needed(&e, 0), "liburt.so"));
    CHECK(e.symbol_count == 4 && elf_export(&e, "export") == 2 && elf_export(&e, "tls") == 3);
    CHECK(!elf_export(&e, "import") && e.tls.size == 16 && e.init_count == 1);
    CHECK(e.relro_size == 0x1000 && !strcmp(e.stamp, "1234"));

    EXPECT(f[1] = 'X', ELF_NOT_ELF64);
    EXPECT(put(f + 18, ELF_AMD64, 2), ELF_WRONG_MACHINE);
    EXPECT(put(f + 16, 2, 2), ELF_NOT_PIE);
    EXPECT(put(f + PHDR + 56 + 4, 7, 4), ELF_WRITABLE_CODE);
    EXPECT(put(f + PHDR + 56 * 8 + 4, 7, 4), ELF_WRITABLE_CODE); // an executable stack
    EXPECT(f[INTERP + 1] = 'x', ELF_INTERPRETER);
    EXPECT(put(f + PHDR + 56 + 40, 0x200, 8), ELF_BAD_SEGMENT); // code longer than its file
    EXPECT(put(f + PHDR + 56 + 8, 0x1008, 8), ELF_BAD_SEGMENT);
    EXPECT(put(f + NOTES + 8, 9, 4), ELF_BAD_NOTE);      // no stamp
    EXPECT(put(f + NOTES + 4, 0x1000, 4), ELF_BAD_NOTE); // past the segment
    EXPECT(tag(f, 12, 22, 0), ELF_TEXT_RELOCATION);
    EXPECT(tag(f, 11, 30, 4), ELF_TEXT_RELOCATION);
    EXPECT(reloc(f, 0, 0x1000, 1027, 0, 0), ELF_TEXT_RELOCATION);
    EXPECT(reloc(f, 0, 0x5000, 1027, 0, 0), ELF_BAD_RELOCATION);
    EXPECT(reloc(f, 1, GOT, 1024, 1, 0), ELF_COPY_RELOCATION);
    EXPECT(reloc(f, 1, GOT, 1032, 0, 0), ELF_IFUNC);
    EXPECT(symbol(f, 2, 8, 0x1a, 7, 0x1000), ELF_IFUNC);
    EXPECT(reloc(f, 1, GOT, 1028, 0, 0), ELF_TLS_MODULE_RELOCATION);
    EXPECT(reloc(f, 1, GOT, 1029, 0, 0), ELF_TLS_MODULE_RELOCATION);
    EXPECT(reloc(f, 1, GOT, 999, 0, 0), ELF_BAD_RELOCATION);
    EXPECT(reloc(f, 1, GOT, 1025, 3, 0), ELF_BAD_RELOCATION); // TLS symbol, not a TLS type
    EXPECT(reloc(f, 1, GOT, 1025, 4, 0), ELF_BAD_RELOCATION); // no such symbol
    EXPECT(symbol(f, 2, 99, 0x12, 7, 0), ELF_BAD_SYMBOL);
    EXPECT(symbol(f, 2, 8, 0x12, 7, LIMIT), ELF_BAD_SYMBOL);
    EXPECT(put(f + HASH + 8, 4, 4), ELF_BAD_DYNAMIC);
    EXPECT(tag(f, 12, 12, 0x1000), ELF_BAD_DYNAMIC); // DT_INIT
    EXPECT(tag(f, 12, 36, 0x1000), ELF_BAD_DYNAMIC); // DT_RELR
    EXPECT(tag(f, 10, 27, 12), ELF_BAD_DYNAMIC);
    EXPECT(tag(f, 0, 1, 1000), ELF_BAD_DYNAMIC);
    EXPECT(tag(f, 2, 10, 27), ELF_BAD_DYNAMIC); // strings not terminated

    good(f);
    for (size_t n = 0; n < 0x2400; n++) {
        uint8_t *copy = malloc(n ? n : 1);
        memcpy(copy, f, n);
        CHECK(open_it(copy, n) != ELF_OK);
        free(copy);
    }
}

static uint64_t seed = 0x9E3779B97F4A7C15;

static uint64_t next(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

// A few bytes, words or tags of the good image replaced by what is likely to
// be at an edge.
static void mutate(unsigned rounds)
{
    static uint8_t base[SIZE], f[SIZE];
    good(base);
    static const uint64_t odd[] = {0,          1,
                                   2,          7,
                                   8,          15,
                                   24,         0x1000,
                                   0x1001,     0x2000,
                                   0x3000,     0xffff,
                                   65536,      UINT32_MAX,
                                   UINT64_MAX, UINT64_MAX - 7,
                                   LIMIT,      LIMIT - 4096,
                                   INT32_MAX};
    // Where the parser looks: headers, notes, tables and the dynamic section.
    static const struct {
        unsigned at, size;
    } hot[] = {{0, 0x40},    {PHDR, 56 * HEADERS}, {NOTES, 0x100}, {SYMTAB, 96},
               {STRTAB, 32}, {HASH, 28},           {RELA, 120},    {DYNAMIC, 0x100}};
    unsigned accepted = 0;
    for (unsigned i = 0; i < rounds; i++) {
        memcpy(f, base, SIZE);
        unsigned changes = 1 + next() % 4;
        for (unsigned k = 0; k < changes; k++) {
            unsigned where = next() % (sizeof hot / sizeof *hot);
            unsigned at = hot[where].at + next() % hot[where].size;
            unsigned width = 1u << next() % 4;
            at = at / width * width;
            uint64_t value = next() % 2 ? odd[next() % (sizeof odd / sizeof *odd)] : next();
            put(f + at, value, (int)width);
        }
        size_t size = next() % 16 ? SIZE : next() % SIZE;
        accepted += open_it(f, size) == ELF_OK;
        one_input(f, size);
    }
    CHECK(accepted > 0); // the mutations reach past the first checks
}

int main(void)
{
    refusals();
    const char *given = getenv("VX_FUZZ_ROUNDS");
    mutate(given ? (unsigned)strtoul(given, nullptr, 10) : 100000);
    return TEST_RESULT();
}

#endif
