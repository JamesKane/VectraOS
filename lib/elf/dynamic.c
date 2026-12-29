// SPDX-License-Identifier: BSD-2-Clause
#include <stdckdint.h>
#include <elf/dynamic.h>

enum {
    PT_LOAD = 1,
    PT_DYNAMIC = 2,
    PT_INTERP = 3,
    PT_NOTE = 4,
    PT_TLS = 7,
    PT_GNU_STACK = 0x6474e551,
    PT_GNU_RELRO = 0x6474e552,
    PF_X = 1,
    PF_W = 2,
    DT_NULL = 0,
    DT_NEEDED = 1,
    DT_PLTRELSZ = 2,
    DT_HASH = 4,
    DT_STRTAB = 5,
    DT_SYMTAB = 6,
    DT_RELA = 7,
    DT_RELASZ = 8,
    DT_RELAENT = 9,
    DT_STRSZ = 10,
    DT_SYMENT = 11,
    DT_INIT = 12,
    DT_FINI = 13,
    DT_REL = 17,
    DT_RELSZ = 18,
    DT_PLTREL = 20,
    DT_TEXTREL = 22,
    DT_JMPREL = 23,
    DT_INIT_ARRAY = 25,
    DT_FINI_ARRAY = 26,
    DT_INIT_ARRAYSZ = 27,
    DT_FINI_ARRAYSZ = 28,
    DT_FLAGS = 30,
    DT_PREINIT_ARRAYSZ = 33,
    DT_RELRSZ = 35,
    DT_RELR = 36,
    DF_TEXTREL = 4,
    STB_LOCAL = 0,
    STB_GLOBAL = 1,
    STB_WEAK = 2,
    STT_TLS = 6,
    STT_GNU_IFUNC = 10,
    STV_DEFAULT = 0,
    STV_PROTECTED = 3,
    SHN_UNDEF = 0,
    SHN_RESERVED = 0xff00,
    NOTE_STAMP = 1,
    NOTE_PROVIDES = 2,
    NOTE_NEEDS = 3,
    R_X86_64_64 = 1,
    R_X86_64_COPY = 5,
    R_X86_64_GLOB_DAT = 6,
    R_X86_64_JUMP_SLOT = 7,
    R_X86_64_RELATIVE = 8,
    R_X86_64_DTPMOD64 = 16,
    R_X86_64_DTPOFF64 = 17,
    R_X86_64_TPOFF64 = 18,
    R_X86_64_TLSDESC = 36,
    R_X86_64_IRELATIVE = 37,
    R_AARCH64_ABS64 = 257,
    R_AARCH64_COPY = 1024,
    R_AARCH64_GLOB_DAT = 1025,
    R_AARCH64_JUMP_SLOT = 1026,
    R_AARCH64_RELATIVE = 1027,
    R_AARCH64_TLS_DTPMOD64 = 1028,
    R_AARCH64_TLS_DTPREL64 = 1029,
    R_AARCH64_TLS_TPREL64 = 1030,
    R_AARCH64_TLSDESC = 1031,
    R_AARCH64_IRELATIVE = 1032,
    SYMBOL_SIZE = 24,
    RELA_SIZE = 24,
    RELOCS_MAX = 1 << 20,
    INIT_MAX = 4096,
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

static uint64_t round_up(uint64_t n, uint64_t to)
{
    return (n + to - 1) / to * to;
}

static bool equal(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a == *b;
}

// The loaded segment holding [address, address + length), or null.
static const struct elf_load_segment *segment_of(const struct elf_image *e, uint64_t address,
                                                 uint64_t length)
{
    for (unsigned i = 0; i < e->segment_count; i++) {
        const struct elf_load_segment *s = &e->segment[i];
        if (address >= s->address && inside(address - s->address, length, s->memory_size))
            return s;
    }
    return nullptr;
}

// Where in the file [address, address + length) of the image comes from. A
// table has to lie in file bytes.
static bool in_file(const struct elf_image *e, uint64_t address, uint64_t length, uint64_t *offset)
{
    const struct elf_load_segment *s = segment_of(e, address, length);
    if (!s || !inside(address - s->address, length, s->file_size))
        return false;
    *offset = s->offset + (address - s->address);
    return true;
}

static enum elf_error read_headers(struct elf_image *e, uint64_t max_memory)
{
    const uint8_t *p = e->data;
    if (e->size < 64)
        return ELF_TRUNCATED;
    if (p[0] != 0x7f || p[1] != 'E' || p[2] != 'L' || p[3] != 'F' || p[4] != 2 || p[5] != 1 ||
        p[6] != 1)
        return ELF_NOT_ELF64;
    if (get16(p + 18) != e->machine)
        return ELF_WRONG_MACHINE;
    if (get16(p + 16) != 3) // ET_DYN
        return ELF_NOT_PIE;
    uint16_t count = get16(p + 56);
    if (get16(p + 54) != 56 || count == 0 || count > 32)
        return ELF_BAD_SEGMENT;
    uint64_t table = get64(p + 32);
    if (!inside(table, count * 56u, e->size))
        return ELF_TRUNCATED;

    uint64_t end = 0;
    for (unsigned i = 0; i < count; i++) {
        const uint8_t *h = p + table + i * 56u;
        uint32_t type = get32(h), flags = get32(h + 4);
        uint64_t offset = get64(h + 8), address = get64(h + 16), file_size = get64(h + 32),
                 memory_size = get64(h + 40), top;
        if (type == PT_GNU_STACK && flags & PF_X)
            return ELF_WRITABLE_CODE;
        if (type == PT_INTERP) {
            static const char path[] = ELF_INTERPRETER_PATH;
            if (file_size != sizeof path || !inside(offset, file_size, e->size))
                return ELF_INTERPRETER;
            for (size_t k = 0; k < sizeof path; k++) {
                if (p[offset + k] != (uint8_t)path[k])
                    return ELF_INTERPRETER;
            }
            e->program = true;
        }
        if (type != PT_LOAD)
            continue;
        if ((flags & PF_W) && (flags & PF_X))
            return ELF_WRITABLE_CODE;
        // Pages of the file are mapped as they are: both ends of the address
        // and the offset agree, and only writable memory is longer than its
        // file bytes.
        if (e->segment_count == ELF_SEGMENTS_MAX || address % ELF_PAGE || offset % ELF_PAGE ||
            address < end || file_size > memory_size ||
            (!(flags & PF_W) && file_size != memory_size) || !memory_size ||
            ckd_add(&top, address, memory_size))
            return ELF_BAD_SEGMENT;
        if (!inside(offset, file_size, e->size))
            return ELF_TRUNCATED;
        if (top > max_memory)
            return ELF_TOO_LARGE;
        end = round_up(top, ELF_PAGE);
        e->segment[e->segment_count++] = (struct elf_load_segment){
            address, offset, file_size, memory_size, flags & PF_W, flags & PF_X};
    }
    if (!e->segment_count)
        return ELF_BAD_SEGMENT;
    e->memory_size = end;

    for (unsigned i = 0; i < count; i++) {
        const uint8_t *h = p + table + i * 56u;
        uint32_t type = get32(h);
        uint64_t address = get64(h + 16), file_size = get64(h + 32), memory_size = get64(h + 40),
                 align = get64(h + 48);
        if (type == PT_TLS && memory_size) {
            align = align ? align : 1;
            uint64_t unused;
            if (e->tls.size || align & (align - 1) || align > ELF_PAGE || address % align ||
                file_size > memory_size || memory_size > max_memory ||
                (file_size && !in_file(e, address, file_size, &unused)))
                return ELF_BAD_SEGMENT;
            e->tls = (struct elf_tls){address, file_size, memory_size, align};
        }
        if (type == PT_GNU_RELRO && memory_size) {
            const struct elf_load_segment *s = segment_of(e, address, memory_size);
            if (e->relro_size || !s || !s->write || address != s->address)
                return ELF_BAD_SEGMENT;
            // The whole pages it covers, which the linker pads it to.
            e->relro_address = address;
            e->relro_size = memory_size / ELF_PAGE * ELF_PAGE;
        }
    }

    uint64_t entry = get64(p + 24);
    if (e->program) {
        const struct elf_load_segment *s = segment_of(e, entry, 1);
        if (!s || !s->execute)
            return ELF_BAD_ENTRY;
        e->entry = entry;
    }
    return ELF_OK;
}

// One entry of a provides or needs note: a name and its hash.
static bool interface_at(const uint8_t *desc, uint64_t size, uint64_t *at, const char **name,
                         const uint8_t **hash)
{
    uint64_t end = *at;
    while (end < size && desc[end])
        end++;
    if (end == *at || end >= size || !inside(end + 1, ELF_HASH_SIZE, size))
        return false;
    *name = (const char *)desc + *at;
    *hash = desc + end + 1;
    *at = end + 1 + ELF_HASH_SIZE;
    return true;
}

static bool interfaces_whole(const uint8_t *desc, uint64_t size)
{
    uint64_t at = 0;
    const char *name;
    const uint8_t *hash;
    while (at < size) {
        if (!interface_at(desc, size, &at, &name, &hash))
            return false;
    }
    return true;
}

// The four strings of the stamp note: arch, variant, compiler, kernel stamp.
static bool stamp_strings(struct elf_image *e, const uint8_t *desc, uint64_t size)
{
    const char *string[4];
    uint64_t at = 0;
    for (unsigned i = 0; i < 4; i++) {
        string[i] = (const char *)desc + at;
        while (at < size && desc[at])
            at++;
        if (at == size)
            return false;
        at++;
    }
    e->stamp_arch = string[0];
    e->stamp = string[3];
    return at == size;
}

static enum elf_error read_notes(struct elf_image *e)
{
    const uint8_t *p = e->data;
    uint64_t table = get64(p + 32);
    uint16_t count = get16(p + 56);
    for (unsigned i = 0; i < count; i++) {
        const uint8_t *h = p + table + i * 56u;
        if (get32(h) != PT_NOTE)
            continue;
        uint64_t offset = get64(h + 8), size = get64(h + 32);
        if (!inside(offset, size, e->size))
            return ELF_TRUNCATED;
        for (uint64_t at = 0; at < size;) {
            if (!inside(at, 12, size))
                return ELF_BAD_NOTE;
            const uint8_t *n = p + offset + at;
            uint64_t name_size = get32(n), desc_size = get32(n + 4);
            uint32_t type = get32(n + 8);
            uint64_t desc = 12 + round_up(name_size, 4), next = desc + round_up(desc_size, 4);
            if (!inside(at, desc + desc_size, size))
                return ELF_BAD_NOTE;
            static const char owner[] = "VectraOS";
            bool ours = name_size == sizeof owner;
            for (size_t k = 0; ours && k < sizeof owner; k++)
                ours = n[12 + k] == (uint8_t)owner[k];
            uint64_t where = offset + at + desc;
            if (ours && type == NOTE_STAMP) {
                if (e->stamp || !stamp_strings(e, p + where, desc_size))
                    return ELF_BAD_NOTE;
            } else if (ours && (type == NOTE_PROVIDES || type == NOTE_NEEDS)) {
                uint64_t *start = type == NOTE_NEEDS ? &e->needs : &e->provides;
                uint64_t *length = type == NOTE_NEEDS ? &e->needs_size : &e->provides_size;
                if (*length || !desc_size || !interfaces_whole(p + where, desc_size))
                    return ELF_BAD_NOTE;
                *start = where;
                *length = desc_size;
            }
            at += next;
        }
    }
    return e->stamp ? ELF_OK : ELF_BAD_NOTE;
}

static enum elf_error read_dynamic(struct elf_image *e)
{
    const uint8_t *p = e->data;
    uint64_t table = get64(p + 32), dynamic = 0, dynamic_size = 0;
    uint16_t count = get16(p + 56);
    bool found = false;
    for (unsigned i = 0; i < count; i++) {
        const uint8_t *h = p + table + i * 56u;
        if (get32(h) != PT_DYNAMIC)
            continue;
        if (found)
            return ELF_BAD_DYNAMIC;
        found = true;
        dynamic = get64(h + 8);
        dynamic_size = get64(h + 32);
        if (!inside(dynamic, dynamic_size, e->size))
            return ELF_TRUNCATED;
    }
    if (!found)
        return ELF_BAD_DYNAMIC;

    uint64_t strtab = 0, symtab = 0, hash = 0, rela = 0, rela_size = 0, jmprel = 0, jmprel_size = 0,
             init = 0, init_size = 0, fini = 0, fini_size = 0;
    for (uint64_t at = 0; at + 16 <= dynamic_size; at += 16) {
        uint64_t tag = get64(p + dynamic + at), value = get64(p + dynamic + at + 8);
        if (tag == DT_NULL)
            break;
        switch (tag) {
        case DT_NEEDED:
            if (e->needed_count == ELF_NEEDED_MAX || value > UINT32_MAX)
                return ELF_BAD_DYNAMIC;
            e->needed[e->needed_count++] = (uint32_t)value;
            break;
        case DT_STRTAB:
            strtab = value;
            break;
        case DT_STRSZ:
            e->strings_size = value;
            break;
        case DT_SYMTAB:
            symtab = value;
            break;
        case DT_SYMENT:
            if (value != SYMBOL_SIZE)
                return ELF_BAD_DYNAMIC;
            break;
        case DT_HASH:
            hash = value;
            break;
        case DT_RELA:
            rela = value;
            break;
        case DT_RELASZ:
            rela_size = value;
            break;
        case DT_RELAENT:
            if (value != RELA_SIZE)
                return ELF_BAD_DYNAMIC;
            break;
        case DT_JMPREL:
            jmprel = value;
            break;
        case DT_PLTRELSZ:
            jmprel_size = value;
            break;
        case DT_PLTREL:
            if (value != DT_RELA)
                return ELF_BAD_DYNAMIC;
            break;
        case DT_INIT_ARRAY:
            init = value;
            break;
        case DT_INIT_ARRAYSZ:
            init_size = value;
            break;
        case DT_FINI_ARRAY:
            fini = value;
            break;
        case DT_FINI_ARRAYSZ:
            fini_size = value;
            break;
        case DT_TEXTREL:
            return ELF_TEXT_RELOCATION;
        case DT_FLAGS:
            if (value & DF_TEXTREL)
                return ELF_TEXT_RELOCATION;
            break;
        // Forms no image of ours has.
        case DT_INIT:
        case DT_FINI:
        case DT_REL:
        case DT_RELSZ:
        case DT_RELR:
        case DT_RELRSZ:
        case DT_PREINIT_ARRAYSZ:
            return ELF_BAD_DYNAMIC;
        default:
            break;
        }
    }

    uint64_t where;
    if (!e->strings_size || e->strings_size > UINT32_MAX ||
        !in_file(e, strtab, e->strings_size, &e->strings) || p[e->strings + e->strings_size - 1] ||
        !in_file(e, hash, 8, &where))
        return ELF_BAD_DYNAMIC;
    e->bucket_count = get32(p + where);
    e->symbol_count = get32(p + where + 4);
    if (!e->bucket_count || e->bucket_count > ELF_SYMBOLS_MAX || !e->symbol_count ||
        e->symbol_count > ELF_SYMBOLS_MAX ||
        !in_file(e, hash, 8 + 4ull * (e->bucket_count + (uint64_t)e->symbol_count), &e->hash) ||
        !in_file(e, symtab, (uint64_t)e->symbol_count * SYMBOL_SIZE, &e->symbols))
        return ELF_BAD_DYNAMIC;
    for (uint32_t i = 0; i < e->needed_count; i++) {
        if (e->needed[i] >= e->strings_size || !p[e->strings + e->needed[i]])
            return ELF_BAD_DYNAMIC;
    }

    if (rela_size % RELA_SIZE || jmprel_size % RELA_SIZE || rela_size / RELA_SIZE > RELOCS_MAX ||
        jmprel_size / RELA_SIZE > RELOCS_MAX ||
        (rela_size && !in_file(e, rela, rela_size, &e->rela)) ||
        (jmprel_size && !in_file(e, jmprel, jmprel_size, &e->jmprel)))
        return ELF_BAD_DYNAMIC;
    e->rela_count = (uint32_t)(rela_size / RELA_SIZE);
    e->jmprel_count = (uint32_t)(jmprel_size / RELA_SIZE);

    if (init_size % 8 || fini_size % 8 || init_size / 8 > INIT_MAX || fini_size / 8 > INIT_MAX ||
        (init_size && (init % 8 || !segment_of(e, init, init_size))) ||
        (fini_size && (fini % 8 || !segment_of(e, fini, fini_size))))
        return ELF_BAD_DYNAMIC;
    e->init_array = init;
    e->init_count = (uint32_t)(init_size / 8);
    e->fini_array = fini;
    e->fini_count = (uint32_t)(fini_size / 8);
    return ELF_OK;
}

static enum elf_error check_symbols(const struct elf_image *e)
{
    const uint8_t *p = e->data;
    for (uint32_t i = 1; i < e->symbol_count; i++) {
        const uint8_t *s = p + e->symbols + (uint64_t)i * SYMBOL_SIZE;
        uint32_t name = get32(s);
        unsigned bind = s[4] >> 4, type = s[4] & 0xf, section = get16(s + 6);
        uint64_t value = get64(s + 8);
        if (type == STT_GNU_IFUNC)
            return ELF_IFUNC;
        if (name >= e->strings_size || bind > STB_WEAK || section >= SHN_RESERVED)
            return ELF_BAD_SYMBOL;
        if (bind != STB_LOCAL && !p[e->strings + name])
            return ELF_BAD_SYMBOL;
        if (section == SHN_UNDEF)
            continue;
        if (type == STT_TLS ? value > e->tls.size : value > e->memory_size)
            return ELF_BAD_SYMBOL;
    }
    for (uint64_t i = 0; i < e->bucket_count + (uint64_t)e->symbol_count; i++) {
        if (get32(p + e->hash + 8 + 4 * i) >= e->symbol_count)
            return ELF_BAD_DYNAMIC;
    }
    return ELF_OK;
}

static uint32_t reloc_type(const struct elf_image *e, uint32_t i)
{
    uint64_t at = i < e->rela_count ? e->rela + (uint64_t)i * RELA_SIZE
                                    : e->jmprel + (uint64_t)(i - e->rela_count) * RELA_SIZE;
    return (uint32_t)get64(e->data + at + 8);
}

static enum elf_error reloc_kind(uint16_t machine, uint32_t type, enum elf_reloc_kind *kind)
{
    bool amd = machine == ELF_AMD64;
    if (type == (amd ? R_X86_64_RELATIVE : R_AARCH64_RELATIVE))
        *kind = ELF_RELOC_RELATIVE;
    else if (type == (amd ? R_X86_64_64 : R_AARCH64_ABS64) ||
             type == (amd ? R_X86_64_GLOB_DAT : R_AARCH64_GLOB_DAT) ||
             type == (amd ? R_X86_64_JUMP_SLOT : R_AARCH64_JUMP_SLOT))
        *kind = ELF_RELOC_SYMBOL;
    else if (type == (amd ? R_X86_64_TPOFF64 : R_AARCH64_TLS_TPREL64))
        *kind = ELF_RELOC_TPREL;
    else if (type == (amd ? R_X86_64_TLSDESC : R_AARCH64_TLSDESC))
        *kind = ELF_RELOC_TLSDESC;
    else if (type == (amd ? R_X86_64_COPY : R_AARCH64_COPY))
        return ELF_COPY_RELOCATION;
    else if (type == (amd ? R_X86_64_IRELATIVE : R_AARCH64_IRELATIVE))
        return ELF_IFUNC;
    else if (type == (amd ? R_X86_64_DTPMOD64 : R_AARCH64_TLS_DTPMOD64) ||
             type == (amd ? R_X86_64_DTPOFF64 : R_AARCH64_TLS_DTPREL64))
        return ELF_TLS_MODULE_RELOCATION;
    else
        return ELF_BAD_RELOCATION;
    return ELF_OK;
}

static enum elf_error check_relocs(struct elf_image *e)
{
    for (uint32_t i = 0; i < e->rela_count + e->jmprel_count; i++) {
        enum elf_reloc_kind kind;
        uint32_t type = reloc_type(e, i);
        enum elf_error error = reloc_kind(e->machine, type, &kind);
        if (error) {
            e->refused_type = type;
            return error;
        }
        struct elf_reloc r;
        elf_reloc(e, i, &r);
        uint64_t length = kind == ELF_RELOC_TLSDESC ? 16 : 8;
        const struct elf_load_segment *s = segment_of(e, r.address, length);
        if (!s)
            return ELF_BAD_RELOCATION;
        if (!s->write)
            return ELF_TEXT_RELOCATION;
        if (r.symbol >= e->symbol_count || (kind == ELF_RELOC_RELATIVE && r.symbol))
            return ELF_BAD_RELOCATION;
        bool tls = kind == ELF_RELOC_TPREL || kind == ELF_RELOC_TLSDESC;
        if (r.symbol) {
            struct elf_symbol symbol;
            elf_symbol(e, r.symbol, &symbol);
            if (symbol.tls != tls)
                return ELF_BAD_RELOCATION;
        } else if (tls && (!e->tls.size || r.addend > e->tls.size)) {
            return ELF_BAD_RELOCATION;
        }
    }
    return ELF_OK;
}

enum elf_error elf_image_open(struct elf_image *e, const void *data, size_t size, uint16_t machine,
                              uint64_t max_memory)
{
    // Field by field: the structure is too large to build on the stack.
    uint8_t *clear = (uint8_t *)e;
    for (size_t i = 0; i < sizeof *e; i++)
        clear[i] = 0;
    e->data = data;
    e->size = size;
    e->machine = machine;

    enum elf_error error = read_headers(e, max_memory);
    if (!error)
        error = read_notes(e);
    if (!error)
        error = read_dynamic(e);
    if (!error)
        error = check_symbols(e);
    if (!error)
        error = check_relocs(e);
    return error;
}

void elf_symbol(const struct elf_image *e, uint32_t i, struct elf_symbol *out)
{
    const uint8_t *s = e->data + e->symbols + (uint64_t)i * SYMBOL_SIZE;
    unsigned bind = s[4] >> 4, type = s[4] & 0xf, visibility = s[5] & 3;
    bool defined = i && get16(s + 6) != SHN_UNDEF;
    *out = (struct elf_symbol){
        .name = i ? (const char *)e->data + e->strings + get32(s) : "",
        .value = get64(s + 8),
        .size = get64(s + 16),
        .defined = defined,
        .weak = bind == STB_WEAK,
        .tls = type == STT_TLS,
        .exported = defined && (bind == STB_GLOBAL || bind == STB_WEAK) &&
                    (visibility == STV_DEFAULT || visibility == STV_PROTECTED),
    };
}

uint32_t elf_export(const struct elf_image *e, const char *name)
{
    uint32_t h = 0;
    for (const char *c = name; *c; c++) {
        h = (h << 4) + (uint8_t)*c;
        h ^= h >> 24 & 0xf0;
        h &= 0x0fffffff;
    }
    const uint8_t *table = e->data + e->hash + 8;
    uint32_t i = get32(table + 4ull * (h % e->bucket_count));
    // A chain can be a loop: no more steps than there are symbols.
    for (uint32_t steps = 0; i && steps < e->symbol_count; steps++) {
        struct elf_symbol s;
        elf_symbol(e, i, &s);
        if (s.exported && equal(s.name, name))
            return i;
        i = get32(table + 4ull * (e->bucket_count + (uint64_t)i));
    }
    return 0;
}

void elf_reloc(const struct elf_image *e, uint32_t i, struct elf_reloc *out)
{
    uint64_t at = i < e->rela_count ? e->rela + (uint64_t)i * RELA_SIZE
                                    : e->jmprel + (uint64_t)(i - e->rela_count) * RELA_SIZE;
    uint64_t info = get64(e->data + at + 8);
    enum elf_reloc_kind kind = ELF_RELOC_RELATIVE;
    (void)reloc_kind(e->machine, (uint32_t)info, &kind);
    *out = (struct elf_reloc){kind, get64(e->data + at), (uint32_t)(info >> 32),
                              get64(e->data + at + 16)};
}

const char *elf_needed(const struct elf_image *e, uint32_t i)
{
    return (const char *)e->data + e->strings + e->needed[i];
}

bool elf_interface(const struct elf_image *e, bool needs, uint64_t *at, const char **name,
                   const uint8_t **hash)
{
    uint64_t start = needs ? e->needs : e->provides;
    uint64_t size = needs ? e->needs_size : e->provides_size;
    return *at < size && interface_at(e->data + start, size, at, name, hash);
}
