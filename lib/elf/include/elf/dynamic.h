// SPDX-License-Identifier: BSD-2-Clause
// What the dynamic loader reads of a position-independent program or shared
// object (system §11.3, §11.4). Every byte of the file is untrusted; everything
// an accessor below returns has been checked by elf_image_open, which reads the
// file and writes nothing.
#pragma once
#include <elf/elf.h>

#define ELF_INTERPRETER_PATH "/lib/ld"

enum {
    ELF_SEGMENTS_MAX = 16,
    ELF_NEEDED_MAX = 32,
    ELF_SYMBOLS_MAX = 1 << 16,
    ELF_HASH_SIZE = 32, // of an interface hash
};

struct elf_load_segment {
    uint64_t address, offset, file_size, memory_size;
    bool write, execute;
};

struct elf_image {
    const uint8_t *data;
    size_t size;
    uint16_t machine;
    bool program;         // it names ELF_INTERPRETER_PATH
    uint64_t entry;       // in code, for a program
    uint64_t memory_size; // whole pages
    unsigned segment_count;
    struct elf_load_segment segment[ELF_SEGMENTS_MAX];
    uint64_t relro_address, relro_size; // whole pages; size 0: none
    struct elf_tls tls;                 // size 0: none

    // Offsets into data; counts of entries.
    uint64_t symbols, strings, strings_size, hash;
    uint32_t symbol_count, bucket_count;
    uint64_t rela, jmprel;
    uint32_t rela_count, jmprel_count;
    uint64_t init_array, fini_array; // addresses in the loaded image
    uint32_t init_count, fini_count;
    uint32_t needed_count;
    uint32_t needed[ELF_NEEDED_MAX]; // string offsets

    // The notes (M00-1 §3.7). stamp_* point at NUL-terminated strings.
    const char *stamp_arch, *stamp;
    uint64_t provides, provides_size, needs, needs_size;

    uint32_t refused_type; // of the relocation that was refused
};

// Checks the whole file against system §11.3.
enum elf_error elf_image_open(struct elf_image *e, const void *data, size_t size, uint16_t machine,
                              uint64_t max_memory);

struct elf_symbol {
    const char *name;
    uint64_t value, size; // value: in the image, or in the TLS block
    bool defined, weak, tls;
    bool exported; // defined, and visible to other images
};

// Symbol i < symbol_count.
void elf_symbol(const struct elf_image *e, uint32_t i, struct elf_symbol *out);

// The index of the exported symbol of the name, or 0.
uint32_t elf_export(const struct elf_image *e, const char *name);

enum elf_reloc_kind {
    ELF_RELOC_RELATIVE, // base + addend
    ELF_RELOC_SYMBOL,   // address of the symbol + addend
    ELF_RELOC_TPREL,    // offset from the thread pointer
    ELF_RELOC_TLSDESC,  // two words: a resolver and its argument
};

struct elf_reloc {
    enum elf_reloc_kind kind;
    uint64_t address; // in the image, in a writable segment
    uint32_t symbol;  // 0: the image itself
    uint64_t addend;
};

// Relocation i < rela_count + jmprel_count.
void elf_reloc(const struct elf_image *e, uint32_t i, struct elf_reloc *out);

const char *elf_needed(const struct elf_image *e, uint32_t i);

// Walks the "name, hash" entries of a provides or needs note: start with
// *at = 0. False past the last.
bool elf_interface(const struct elf_image *e, bool needs, uint64_t *at, const char **name,
                   const uint8_t **hash);
