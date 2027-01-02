// SPDX-License-Identifier: BSD-2-Clause
// PCI configuration space (PCI Express Base Specification). Every value read
// is the device's and untrusted: walks are bounded and ranges checked.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define PCI_BARS 6
#define PCI_NONE 0xffffffffu

// How configuration space and time are reached. bdf is bus<<8 | device<<3 |
// function; offset is aligned to width, which is 1, 2 or 4.
struct pci_ops {
    uint32_t (*read)(void *ctx, uint32_t bdf, uint32_t offset, unsigned width);
    void (*write)(void *ctx, uint32_t bdf, uint32_t offset, unsigned width, uint32_t value);
    void (*sleep_us)(void *ctx, uint32_t us);
    void *ctx;
};

enum pci_bar_flags : uint32_t {
    PCI_BAR_IO = 1,
    PCI_BAR_64 = 2,
    PCI_BAR_PREFETCH = 4,
    PCI_BAR_BAD = 8, // its size cannot be believed: size 0, base as read
};

struct pci_bar {
    uint64_t base, size; // bus addresses; size 0: none, or the upper half
    uint32_t flags;
};

struct pci_function {
    uint16_t segment;
    uint8_t bus, device, function;
    uint16_t vendor, id, subvendor, subsystem;
    uint8_t class_code, subclass, progif, revision;
    bool bridge;
    uint8_t secondary, subordinate; // of a bridge
    uint32_t parent;                // index of the bridge above, or PCI_NONE
    struct pci_bar bar[PCI_BARS];
    // A bridge's forwarded memory windows: base and limit + 1, 0 if closed.
    uint64_t window_base[2], window_end[2];
    uint16_t msi, msix, express; // capability offsets, 0 if absent
    uint16_t msix_count;
    uint8_t msix_table_bar, msix_pba_bar;
    uint32_t msix_table, msix_pba; // offsets in their BARs
    bool flr;
};

static inline uint32_t pci_bdf(const struct pci_function *f)
{
    return (uint32_t)f->bus << 8 | (uint32_t)f->device << 3 | f->function;
}

// The requester id streams and messages know the function by.
static inline uint32_t pci_requester(const struct pci_function *f)
{
    return (uint32_t)f->segment << 16 | pci_bdf(f);
}

// Every function reachable from bus first, bridges before what is behind them.
// Buses outside [first, last] are never read. Returns how many, at most max;
// *left_out counts the rest.
size_t pci_enumerate(const struct pci_ops *ops, uint16_t segment, uint8_t first, uint8_t last,
                     struct pci_function *out, size_t max, size_t *left_out);

// Whether bus mastering goes off on a function nothing drives: a bridge forwards
// for what is behind it, and a display keeps what may be scanned out.
static inline bool pci_sweepable(const struct pci_function *f)
{
    return !f->bridge && f->class_code != 0x03;
}

// True if it has a transaction outstanding (PCI Express device status).
bool pci_pending(const struct pci_ops *ops, const struct pci_function *f);

// Drivers §4.5 step 3: bus mastering off on every sweepable function of the
// segment, then at most 500 ms, shared, for what is outstanding. *swept counts
// them; returns how many still have a transaction pending.
size_t pci_sweep(const struct pci_ops *ops, uint16_t segment, const struct pci_function *f,
                 size_t n, size_t *swept);

// Bus mastering off; the rest of the command register as it was.
void pci_master_off(const struct pci_ops *ops, const struct pci_function *f);
// Memory decode on, the rest as it was.
void pci_decode(const struct pci_ops *ops, const struct pci_function *f);
// Memory decode and bus mastering on, INTx off.
void pci_enable(const struct pci_ops *ops, const struct pci_function *f);
// Enable Relaxed Ordering off in Device Control, of a PCI Express function.
void pci_ordered(const struct pci_ops *ops, const struct pci_function *f);

enum pci_stopped {
    PCI_STOPPED_RESET,  // function-level reset: it holds no address and no work
    PCI_STOPPED_QUIET,  // no reset to give it, but nothing is outstanding
    PCI_STOPPED_UNSURE, // it may still be at work: its memory stays frozen
};

// Drivers §4.3 step 2, after its driver can no longer reach it: interrupts and
// bus mastering off, outstanding transactions waited for, a function-level
// reset where there is one, and the header put back.
enum pci_stopped pci_function_stop(const struct pci_ops *ops, const struct pci_function *f);
