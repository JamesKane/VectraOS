// SPDX-License-Identifier: BSD-2-Clause
#include <stdlib.h>
#include <string.h>
#include <elf/elf.h>
#include <rt/test.h>

// A small good image: headers and code, then data with a dynamic section and one
// relative relocation.
enum { SIZE = 0x1100, PHDR = 64, DYNAMIC = 0x1000, RELA = 0x1080, TARGET = 0x10a0 };

static void put(uint8_t *p, uint64_t value, int bytes)
{
    for (int i = 0; i < bytes; i++)
        p[i] = (uint8_t)(value >> (8 * i));
}

static void segment(uint8_t *f, int i, uint32_t type, uint32_t flags, uint64_t offset,
                    uint64_t file, uint64_t memory)
{
    uint8_t *p = f + PHDR + 56 * i;
    put(p, type, 4);
    put(p + 4, flags, 4);
    put(p + 8, offset, 8);
    put(p + 16, offset, 8);
    put(p + 32, file, 8);
    put(p + 40, memory, 8);
}

static void good(uint8_t *f)
{
    memset(f, 0, SIZE);
    memcpy(f, "\177ELF\2\1\1", 7);
    put(f + 16, 3, 2);
    put(f + 18, ELF_ARM64, 2);
    put(f + 24, 0x200, 8);
    put(f + 32, PHDR, 8);
    put(f + 54, 56, 2);
    put(f + 56, 3, 2);
    segment(f, 0, 1, 5, 0, 0x400, 0x400);       // code
    segment(f, 1, 1, 6, 0x1000, 0x100, 0x2000); // data
    segment(f, 2, 2, 6, DYNAMIC, 0x40, 0x40);   // dynamic
    put(f + DYNAMIC, 7, 8);
    put(f + DYNAMIC + 8, RELA, 8);
    put(f + DYNAMIC + 16, 8, 8);
    put(f + DYNAMIC + 24, 24, 8);
    put(f + RELA, TARGET, 8);
    put(f + RELA + 8, 1027, 8);
    put(f + RELA + 16, 0x234, 8);
}

static enum elf_error try(const uint8_t *f, size_t size)
{
    struct elf e;
    enum elf_error error = elf_open(&e, f, size, ELF_ARM64, 1 << 20);
    if (error)
        return error;
    uint8_t *image = malloc(e.memory_size);
    error = elf_load(&e, image, 0x40000000);
    free(image);
    return error;
}

#define EXPECT(change, want)                                                                       \
    do {                                                                                           \
        good(f);                                                                                   \
        change;                                                                                    \
        CHECK(try(f, SIZE) == (want));                                                             \
    } while (0)

int main(void)
{
    static uint8_t f[SIZE];
    good(f);
    struct elf e;
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(e.entry == 0x200 && e.memory_size == 0x3000);
    static uint8_t image[0x3000];
    memset(image, 0xaa, sizeof image);
    CHECK(elf_load(&e, image, 0x40000000) == ELF_OK);
    uint64_t value;
    memcpy(&value, image + TARGET, 8);
    CHECK(value == 0x40000234);
    CHECK(image[0x2fff] == 0 && image[0x800] == 0);

    EXPECT(f[0] = 0, ELF_NOT_ELF64);
    EXPECT(f[4] = 1, ELF_NOT_ELF64);
    EXPECT(put(f + 18, ELF_AMD64, 2), ELF_WRONG_MACHINE);
    EXPECT(put(f + 16, 2, 2), ELF_NOT_PIE);
    EXPECT(segment(f, 2, 3, 4, 0x300, 8, 8), ELF_INTERPRETER);
    EXPECT(put(f + 56, 0, 2), ELF_BAD_SEGMENT);
    EXPECT(put(f + 56, 17, 2), ELF_BAD_SEGMENT);
    EXPECT(put(f + 32, SIZE - 8, 8), ELF_TRUNCATED);
    EXPECT(put(f + 32, UINT64_MAX - 8, 8), ELF_TRUNCATED);
    EXPECT(segment(f, 0, 1, 7, 0, 0x400, 0x400), ELF_WRITABLE_CODE);
    EXPECT(segment(f, 1, 1, 6, 0x800, 0x100, 0x100), ELF_BAD_SEGMENT); // unaligned
    EXPECT(segment(f, 1, 1, 6, 0, 0x100, 0x100), ELF_BAD_SEGMENT);     // shares a page
    EXPECT(segment(f, 1, 1, 6, 0x1000, 0x200, 0x100), ELF_BAD_SEGMENT);
    EXPECT(segment(f, 1, 1, 6, 0x1000, 0x1000, 0x2000), ELF_TRUNCATED);
    EXPECT(segment(f, 1, 1, 6, 0x1000, 0x100, UINT64_MAX), ELF_BAD_SEGMENT);
    EXPECT(segment(f, 1, 1, 6, 0x1000, 0x100, 1 << 21), ELF_TOO_LARGE);
    EXPECT(put(f + 24, 0x1000, 8), ELF_BAD_ENTRY);
    EXPECT(put(f + DYNAMIC + 24, 1 << 20, 8), ELF_BAD_DYNAMIC);
    EXPECT(put(f + DYNAMIC + 32, 1, 8), ELF_BAD_DYNAMIC);  // DT_NEEDED
    EXPECT(put(f + RELA + 8, 257, 8), ELF_BAD_RELOCATION); // another type
    EXPECT(put(f + RELA, 0x100, 8), ELF_BAD_RELOCATION);   // into code
    EXPECT(put(f + RELA, TARGET + 1, 8), ELF_OK);          // packed structures hold these
    EXPECT(put(f + RELA, 0x2ffc, 8), ELF_BAD_RELOCATION);  // runs past the end
    EXPECT(put(f + RELA, UINT64_MAX - 7, 8), ELF_BAD_RELOCATION);

    struct elf_tls tls;

    // What was checked at open is what is used, whatever the bytes say later.
    good(f);
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    put(f + 32, UINT64_MAX - 8, 8);                 // the table
    put(f + 56, UINT16_MAX, 2);                     // how many
    segment(f, 1, 1, 6, 1 << 30, 1 << 30, 1 << 30); // the data segment
    struct elf_segment seg;
    CHECK(elf_segment(&e, 1, &seg) && seg.offset == 0x1000 && seg.size == 0x2000);
    CHECK(!elf_segment(&e, 2, &seg));
    CHECK(elf_load(&e, image, 0x40000000) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_NO_TLS);

    // The thread-local segment, in place of the dynamic one.
    good(f);
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_NO_TLS);
    segment(f, 2, 7, 4, 0x1040, 8, 24);
    put(f + PHDR + 56 * 2 + 48, 64, 8); // alignment
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_OK);
    CHECK(tls.offset == 0x1040 && tls.file_size == 8 && tls.size == 24 && tls.align == 64);
    put(f + PHDR + 56 * 2 + 48, 48, 8);
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_BAD_SEGMENT);
    put(f + PHDR + 56 * 2 + 48, 8, 8);
    segment(f, 2, 7, 4, 0x8000, 8, 24); // outside the image
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_BAD_SEGMENT);
    segment(f, 2, 7, 4, 0x1040, 32, 24);
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_tls(&e, &tls) == ELF_BAD_SEGMENT);

    // A symbol table with a defined and then an undefined symbol.
    good(f);
    put(f + 40, 0x400, 8); // section headers
    put(f + 58, 64, 2);
    put(f + 60, 1, 2);
    put(f + 0x400 + 4, 2, 4); // SHT_SYMTAB
    put(f + 0x400 + 24, 0x500, 8);
    put(f + 0x400 + 32, 48, 8);
    put(f + 0x500 + 24 + 6, 1, 2); // defined in section 1
    CHECK(elf_open(&e, f, SIZE, ELF_ARM64, 1 << 20) == ELF_OK);
    CHECK(elf_check_symbols(&e) == ELF_OK);
    put(f + 0x500 + 24 + 6, 0, 2);
    CHECK(elf_check_symbols(&e) == ELF_UNDEFINED_SYMBOL);
    put(f + 0x400 + 32, SIZE, 8);
    CHECK(elf_check_symbols(&e) == ELF_TRUNCATED);

    // Every truncation is refused or harmless, and none reads past the end.
    good(f);
    for (size_t size = 0; size < SIZE; size++) {
        uint8_t *copy = malloc(size ? size : 1);
        memcpy(copy, f, size);
        CHECK(size >= 0x1100 || try(copy, size) != ELF_OK);
        free(copy);
    }
    return TEST_RESULT();
}
