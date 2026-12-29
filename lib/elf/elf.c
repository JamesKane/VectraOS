// SPDX-License-Identifier: BSD-2-Clause
#include <stdckdint.h>
#include <elf/elf.h>

enum {
    PT_LOAD = 1,
    PT_DYNAMIC = 2,
    PT_INTERP = 3,
    PT_TLS = 7,
    PF_X = 1,
    PF_W = 2,
    DT_NULL = 0,
    DT_NEEDED = 1,
    DT_PLTRELSZ = 2,
    DT_RELA = 7,
    DT_RELASZ = 8,
    DT_RELAENT = 9,
    DT_RELSZ = 18,
    DT_RELRSZ = 35,
    SHT_SYMTAB = 2,
    R_X86_64_RELATIVE = 8,
    R_AARCH64_RELATIVE = 1027,
};

static uint16_t get16(const uint8_t *p)
{
    return (uint16_t)(p[0] | p[1] << 8);
}

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)get16(p) | (uint32_t)get16(p + 2) << 16;
}

static uint64_t get64(const uint8_t *p)
{
    return (uint64_t)get32(p) | (uint64_t)get32(p + 4) << 32;
}

static bool inside(uint64_t offset, uint64_t length, uint64_t size)
{
    return offset <= size && length <= size - offset;
}

static struct elf_program_header header_at(const uint8_t *p)
{
    return (struct elf_program_header){get32(p),      get32(p + 4),  get64(p + 8), get64(p + 16),
                                       get64(p + 32), get64(p + 40), get64(p + 48)};
}

enum elf_error elf_open(struct elf *e, const void *data, size_t size, uint16_t machine,
                        uint64_t max_memory)
{
    const uint8_t *p = data;
    *e = (struct elf){.data = data, .size = size, .machine = machine};
    if (size < 64)
        return ELF_TRUNCATED;
    if (p[0] != 0x7f || p[1] != 'E' || p[2] != 'L' || p[3] != 'F' || p[4] != 2 || p[5] != 1 ||
        p[6] != 1)
        return ELF_NOT_ELF64;
    if (get16(p + 18) != machine)
        return ELF_WRONG_MACHINE;
    if (get16(p + 16) != 3) // ET_DYN
        return ELF_NOT_PIE;

    uint16_t count = get16(p + 56);
    if (get16(p + 54) != 56 || count == 0 || count > ELF_STATIC_SEGMENTS_MAX)
        return ELF_BAD_SEGMENT;
    uint64_t table = get64(p + 32);
    if (!inside(table, count * 56u, size))
        return ELF_TRUNCATED;

    uint64_t end = 0; // of the pages used so far
    uint64_t entry = get64(p + 24);
    bool entry_in_code = false;
    for (unsigned i = 0; i < count; i++) {
        struct elf_program_header s = header_at(p + table + i * 56u);
        e->segment[i] = s;
        if (s.type == PT_INTERP)
            return ELF_INTERPRETER;
        if (s.type != PT_LOAD)
            continue;
        if ((s.flags & PF_W) && (s.flags & PF_X))
            return ELF_WRITABLE_CODE;
        uint64_t top;
        if (s.address % ELF_PAGE || s.address < end || s.file_size > s.memory_size ||
            ckd_add(&top, s.address, s.memory_size))
            return ELF_BAD_SEGMENT;
        if (!inside(s.offset, s.file_size, size))
            return ELF_TRUNCATED;
        if (top > max_memory)
            return ELF_TOO_LARGE;
        end = (top + ELF_PAGE - 1) / ELF_PAGE * ELF_PAGE;
        if ((s.flags & PF_X) && entry >= s.address && entry < top)
            entry_in_code = true;
    }
    if (!entry_in_code)
        return ELF_BAD_ENTRY;
    if (end > max_memory)
        return ELF_TOO_LARGE;
    e->entry = entry;
    e->memory_size = end;
    e->segment_count = count;
    return ELF_OK;
}

bool elf_segment(const struct elf *e, unsigned i, struct elf_segment *out)
{
    for (unsigned k = 0; k < e->segment_count; k++) {
        struct elf_program_header s = e->segment[k];
        if (s.type != PT_LOAD || i--)
            continue;
        uint64_t top = (s.address + s.memory_size + ELF_PAGE - 1) / ELF_PAGE * ELF_PAGE;
        *out = (struct elf_segment){.offset = s.address,
                                    .size = top - s.address,
                                    .write = s.flags & PF_W,
                                    .execute = s.flags & PF_X,
                                    .file_offset = s.offset,
                                    .file_size = s.file_size};
        return true;
    }
    return false;
}

static bool mapped(const struct elf *e, uint64_t address, uint64_t length, uint32_t flags);

enum elf_error elf_tls(const struct elf *e, struct elf_tls *out)
{
    for (unsigned i = 0; i < e->segment_count; i++) {
        struct elf_program_header s = e->segment[i];
        if (s.type != PT_TLS || !s.memory_size)
            continue;
        uint64_t align = s.align ? s.align : 1;
        if (align & (align - 1) || align > ELF_PAGE || s.address % align ||
            s.file_size > s.memory_size || s.memory_size > e->memory_size ||
            (s.file_size && !mapped(e, s.address, s.file_size, 0)))
            return ELF_BAD_SEGMENT;
        *out = (struct elf_tls){s.address, s.file_size, s.memory_size, align};
        return ELF_OK;
    }
    return ELF_NO_TLS;
}

// True if [address, address + length) lies in one loaded segment with the flags.
static bool mapped(const struct elf *e, uint64_t address, uint64_t length, uint32_t flags)
{
    for (unsigned i = 0; i < e->segment_count; i++) {
        struct elf_program_header s = e->segment[i];
        if (s.type == PT_LOAD && (s.flags & flags) == flags && address >= s.address &&
            inside(address - s.address, length, s.memory_size))
            return true;
    }
    return false;
}

static enum elf_error relocate(const struct elf *e, uint8_t *image, uint64_t base)
{
    uint64_t rela = 0, rela_size = 0;
    for (unsigned i = 0; i < e->segment_count; i++) {
        struct elf_program_header s = e->segment[i];
        if (s.type != PT_DYNAMIC)
            continue;
        if (!inside(s.offset, s.file_size, e->size))
            return ELF_TRUNCATED;
        for (uint64_t at = 0; at + 16 <= s.file_size; at += 16) {
            uint64_t tag = get64(e->data + s.offset + at);
            uint64_t value = get64(e->data + s.offset + at + 8);
            if (tag == DT_NULL)
                break;
            if (tag == DT_RELA)
                rela = value;
            else if (tag == DT_RELASZ)
                rela_size = value;
            else if (tag == DT_RELAENT && value != 24)
                return ELF_BAD_DYNAMIC;
            else if (tag == DT_NEEDED ||
                     ((tag == DT_PLTRELSZ || tag == DT_RELSZ || tag == DT_RELRSZ) && value))
                return ELF_BAD_DYNAMIC;
        }
    }
    if (!rela_size)
        return ELF_OK;
    if (rela_size % 24 || !mapped(e, rela, rela_size, 0))
        return ELF_BAD_DYNAMIC;

    uint32_t relative = e->machine == ELF_AMD64 ? R_X86_64_RELATIVE : R_AARCH64_RELATIVE;
    for (uint64_t at = 0; at < rela_size; at += 24) {
        // Read from the loaded copy: the table is inside a segment.
        const uint8_t *r = image + rela + at;
        uint64_t where = get64(r);
        uint64_t info = get64(r + 8);
        uint64_t addend = get64(r + 16);
        // Not necessarily aligned: a packed structure may hold an address.
        if (info != relative || !mapped(e, where, 8, PF_W))
            return ELF_BAD_RELOCATION;
        uint64_t value = base + addend;
        for (int i = 0; i < 8; i++)
            image[where + (unsigned)i] = (uint8_t)(value >> (8 * i));
    }
    return ELF_OK;
}

enum elf_error elf_load(const struct elf *e, void *dst, uint64_t base)
{
    uint8_t *image = dst;
    for (uint64_t i = 0; i < e->memory_size; i++)
        image[i] = 0;
    for (unsigned i = 0; i < e->segment_count; i++) {
        struct elf_program_header s = e->segment[i];
        if (s.type != PT_LOAD)
            continue;
        for (uint64_t j = 0; j < s.file_size; j++)
            image[s.address + j] = e->data[s.offset + j];
    }
    return relocate(e, image, base);
}

enum elf_error elf_check_symbols(const struct elf *e)
{
    uint64_t table = get64(e->data + 40);
    uint16_t count = get16(e->data + 60);
    if (get16(e->data + 58) != 64 || !inside(table, count * 64ull, e->size))
        return ELF_TRUNCATED;
    for (unsigned i = 0; i < count; i++) {
        const uint8_t *section = e->data + table + i * 64ull;
        if (get32(section + 4) != SHT_SYMTAB)
            continue;
        uint64_t offset = get64(section + 24);
        uint64_t length = get64(section + 32);
        if (!inside(offset, length, e->size))
            return ELF_TRUNCATED;
        for (uint64_t at = 24; at + 24 <= length; at += 24) { // symbol 0 is empty
            if (get16(e->data + offset + at + 6) == 0)
                return ELF_UNDEFINED_SYMBOL;
        }
    }
    return ELF_OK;
}

const char *elf_error_text(enum elf_error error)
{
    static const char *const text[] = {
        [ELF_OK] = "ok",
        [ELF_TRUNCATED] = "truncated",
        [ELF_NOT_ELF64] = "not little-endian ELF64",
        [ELF_WRONG_MACHINE] = "wrong machine",
        [ELF_NOT_PIE] = "not position-independent",
        [ELF_INTERPRETER] = "has an interpreter",
        [ELF_BAD_SEGMENT] = "bad segment",
        [ELF_WRITABLE_CODE] = "a segment is writable and executable",
        [ELF_TOO_LARGE] = "too large",
        [ELF_BAD_ENTRY] = "entry is not in code",
        [ELF_BAD_DYNAMIC] = "bad dynamic section",
        [ELF_BAD_RELOCATION] = "bad relocation",
        [ELF_UNDEFINED_SYMBOL] = "undefined symbol",
        [ELF_NO_TLS] = "no thread-local segment",
        [ELF_BAD_NOTE] = "a missing or bad note",
        [ELF_TEXT_RELOCATION] = "a text relocation",
        [ELF_COPY_RELOCATION] = "a copy relocation",
        [ELF_IFUNC] = "an indirect function",
        [ELF_TLS_MODULE_RELOCATION] = "a TLS module relocation (build with TLS descriptors)",
        [ELF_BAD_SYMBOL] = "a bad symbol",
    };
    return text[error];
}
