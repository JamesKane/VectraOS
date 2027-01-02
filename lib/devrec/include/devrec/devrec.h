// SPDX-License-Identifier: BSD-2-Clause
// Driver records and matching (drivers §3.2), and the plan of one function's
// grant (§3.3, §3.4). Policy only: no system calls. Every device value is
// untrusted (I10); the plan is what keeps a driver to its own device (I1, I2).
#pragma once
#include <abi/abi.h>
#include <pci/pci.h>
#include <stddef.h>

#define DEVREC_RULES_MAX 16
#define DEVREC_NAME_MAX 31

enum devrec_rule_kind : uint32_t {
    DEVREC_PCI,
    DEVREC_PCI_CLASS, // progif 0x100: any
    DEVREC_ACPI,      // ACPI and devicetree devices arrive with their sources
    DEVREC_ACPI_COMPATIBLE,
    DEVREC_DT,
};

struct devrec_rule {
    enum devrec_rule_kind kind;
    uint16_t vendor, device;
    uint8_t class_code, subclass;
    uint16_t progif;
    const char *text; // acpi, acpi-compatible, dt
};

struct devrec {
    const char *name, *cls, *describe;
    struct devrec_rule rule[DEVREC_RULES_MAX];
    unsigned rules;
    bool leave; // a device left alone on purpose; describe says why
    bool fallback, own_mmu;
    unsigned dma_bits, priority; // 0: not said
};

struct devrec_error {
    unsigned line;
    const char *why;
};

// One record from one file. It points into scratch (length + 1 bytes).
bool devrec_parse(struct devrec *out, const char *text, size_t length, char *scratch,
                  struct devrec_error *error);
// The first record sharing a rule with an earlier one, or -1: no two may.
int devrec_clash(const struct devrec *records, size_t count);

enum devrec_match_kind {
    DEVREC_NONE,
    DEVREC_BOUND,
    DEVREC_LEFT,
    DEVREC_AMBIGUOUS, // two at the deciding level: neither binds
};

struct devrec_match {
    enum devrec_match_kind kind;
    int record, other; // other: of an ambiguous pair
};

// The first level with any match decides: the exact id, then the class with
// progif, then without; a fallback record only when no other matches at all.
struct devrec_match devrec_match(const struct devrec *records, size_t count,
                                 const struct pci_function *f);

// ---- the platform record (drivers §2.1; M07-1 §4.5) ----

// Whether f must be told not to reorder its transactions: a fact of the board,
// by the OEM id and OEM table id of its MCFG.
bool devrec_ordered(const char oem[6], const char table[8], const struct pci_function *f);

// ---- the grant ----

#define DEVREC_WINDOWS_MAX 12
#define DEVREC_VECTORS_MAX 8

struct devrec_window {
    char name[8];   // "config", "bar0".."bar5"
    uint32_t index; // the piece's first page within the BAR
    uint64_t base, length;
    bool read_only;
};

struct devrec_grant {
    struct devrec_window window[DEVREC_WINDOWS_MAX];
    unsigned windows;
    // Pages of the MSI-X table and pending bits: devmgr writes the table, so no
    // driver is given them.
    struct vx_range table[2];
    unsigned tables;
    uint64_t table_address; // of the first entry
    uint32_t vectors;       // 0: the function has no MSI-X
    struct vx_dma_identity identity;
    uint32_t refused_bars; // a bit for each BAR withheld as not its own
};

// One MCFG allocation, and what its host bridge forwards, from the ACPI
// namespace (M06-1 §4.3).
#define DEVREC_HOST_WINDOWS 8

struct devrec_alloc {
    uint16_t segment;
    uint8_t first, last; // buses
    struct vx_range ecam;
};

struct devrec_host {
    uint16_t segment;
    uint8_t first, last;
    unsigned windows;
    struct vx_range window[DEVREC_HOST_WINDOWS];
};

struct devrec_bus {
    const struct pci_function *function; // every one enumerated
    size_t functions;
    const struct vx_range *ecam; // every decoded config space
    size_t ecams;
    uint64_t page_size;
    size_t left_out; // functions there was no room for: nothing is granted
    // The host bridges whose windows are known. A function of a root bus behind
    // one of them is given only what is inside a window of it.
    const struct devrec_host *host;
    size_t hosts;
};

// Whether segment's host windows are known from answer (null: there is none; else
// one that acpidev_check passed), and if so, into host, one for each allocation
// of the segment (at most max). Null: known; else why not.
const char *devrec_host_windows(const void *answer, const struct devrec_alloc *alloc, size_t allocs,
                                uint16_t segment, const struct pci_function *functions,
                                size_t count, struct devrec_host *host, size_t max, size_t *hosts);

// What stream_exclude is told of a segment whose windows are known: every memory
// window of every host bridge of it, every BAR and bridge window enumerated, and
// every allocation's config space.
size_t devrec_known_excluded(const void *answer, const struct devrec_alloc *alloc, size_t allocs,
                             uint16_t segment, const struct pci_function *functions, size_t count,
                             struct vx_range *out, size_t max);

// The grant of bus->function[which], whose 4 KiB of config space is at config.
// vectors: how many the driver wants. A BAR is refused if its pages hold
// anything that is another's (a BAR, config space), a bridge above does not
// forward them, or its size cannot be believed; an MSI-X table or pending bits
// in such a BAR leave the function without vectors. False: nothing may be
// granted, or there is no room for the windows.
bool devrec_grant(const struct devrec_bus *bus, size_t which, uint64_t config, unsigned vectors,
                  struct devrec_grant *out);

// What stream_exclude is told of a segment, the firmware's bridge windows being
// unread (drivers §3.4): all below 4 GiB, and every BAR and bridge window above
// it. At most max (2 at least) ranges: the nearest are joined to fit.
size_t devrec_excluded(const struct pci_function *functions, size_t count, uint16_t segment,
                       struct vx_range *out, size_t max);
