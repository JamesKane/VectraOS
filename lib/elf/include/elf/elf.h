// SPDX-License-Identifier: BSD-2-Clause
// The one ELF64 reader (platform §3.8). Every byte of the file is untrusted.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum elf_machine {
    ELF_AMD64 = 62,
    ELF_ARM64 = 183,
};

enum elf_error {
    ELF_OK,
    ELF_TRUNCATED,
    ELF_NOT_ELF64,
    ELF_WRONG_MACHINE,
    ELF_NOT_PIE,
    ELF_INTERPRETER,
    ELF_BAD_SEGMENT,
    ELF_WRITABLE_CODE,
    ELF_TOO_LARGE,
    ELF_BAD_ENTRY,
    ELF_BAD_DYNAMIC,
    ELF_BAD_RELOCATION,
    ELF_UNDEFINED_SYMBOL,
    ELF_NO_TLS,
    // The dynamic loader's refusals (elf/dynamic.h).
    ELF_BAD_NOTE,
    ELF_TEXT_RELOCATION,
    ELF_COPY_RELOCATION,
    ELF_IFUNC,
    ELF_TLS_MODULE_RELOCATION,
    ELF_BAD_SYMBOL,
};

#define ELF_PAGE 4096

enum { ELF_STATIC_SEGMENTS_MAX = 16 };

// A program header, as elf_open read it.
struct elf_program_header {
    uint32_t type, flags;
    uint64_t offset, address, file_size, memory_size, align;
};

struct elf {
    const uint8_t *data;
    size_t size;
    uint16_t machine;
    uint64_t entry;       // offset from the load address
    uint64_t memory_size; // bytes the loaded image takes, whole pages
    // The headers, read once: the bytes at data may be shared, and what was
    // checked is what is used.
    unsigned segment_count;
    struct elf_program_header segment[ELF_STATIC_SEGMENTS_MAX];
};

// Checks a static PIE: header, segments and entry. Nothing is written.
enum elf_error elf_open(struct elf *e, const void *data, size_t size, uint16_t machine,
                        uint64_t max_memory);

// Copies the image to dst (memory_size bytes), zeroes the rest and applies the
// relative relocations as for an image running at base. On an error the bytes
// at dst must not be run.
enum elf_error elf_load(const struct elf *e, void *dst, uint64_t base);

struct elf_segment {
    uint64_t offset, size; // in the loaded image, whole pages
    bool write, execute;
    uint64_t file_offset, file_size; // where its bytes are in the file
};

// The i-th loadable segment. False past the last.
bool elf_segment(const struct elf *e, unsigned i, struct elf_segment *out);

struct elf_tls {
    uint64_t offset; // of the initial data, in the loaded image
    uint64_t file_size, size, align;
};

// The thread-local segment of a checked image. ELF_NO_TLS if it has none;
// ELF_BAD_SEGMENT if what it says does not fit the image.
enum elf_error elf_tls(const struct elf *e, struct elf_tls *out);

// ELF_UNDEFINED_SYMBOL if the symbol table names one. For build-time checks.
enum elf_error elf_check_symbols(const struct elf *e);

const char *elf_error_text(enum elf_error error);
