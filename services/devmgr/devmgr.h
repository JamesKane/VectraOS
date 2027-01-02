// SPDX-License-Identifier: BSD-2-Clause
// Inside devmgr.
#pragma once
#include <acpi/acpi.h>
#include <devrec/devrec.h>
#include <dispatch/dispatch.h>
#include <node/tree.h>
#include <urt/runtime.h>

#define DEVICES_MAX 256
#define SEGMENTS_MAX 8
#define RECORDS_MAX 32
#define BOUND_MAX 16
#define BUS_BYTES (UINT64_C(1) << 20)

// Nanoseconds of the counter clock.
uint64_t devmgr_now(void);

struct mapping {
    uint64_t base, length, at;
    struct handle window;
};

bool map_range(struct handle lease, uint64_t base, uint64_t length, uint32_t type, uint32_t access,
               struct mapping *out);
void unmap_range(struct mapping *m);

struct segment {
    uint64_t base; // of config space for bus 0, decoded or not
    uint16_t number;
    uint8_t first, last;
    // Config space as it is reached: one bus's megabyte at a time.
    struct handle lease;
    struct mapping bus;
    uint64_t refused; // a bus with no window: not asked for again
    struct pci_ops ops;
    struct machine *machine; // a segment may have several allocations
};

struct machine {
    struct handle lease; // on all hardware
    struct segment segment[SEGMENTS_MAX];
    unsigned segments;
    struct pci_function function[DEVICES_MAX];
    size_t functions, left_out;
    // The MCFG allocations, as segment[] is; the host bridges whose windows are
    // known; and what acpid said, or null.
    struct devrec_alloc alloc[SEGMENTS_MAX];
    struct devrec_host host[SEGMENTS_MAX];
    size_t hosts;
    const void *acpi;
    bool windows_known;        // of every segment
    char oem[6], oem_table[8]; // of the MCFG
};

// devmgr's namespace, made on first use; null if there is none.
struct ns *devmgr_ns(void);
// Runs acpid over the definition blocks and returns its answer, checked, or null.
const void *acpi_ask(const struct acpi_platform *p, const struct acpi_memory *m);
// "die" or "hang" where a debug build's boot test asked acpid to; else null.
const char *acpi_fault(void);

// Reads the firmware's tables and enumerates every segment, and tells the kernel
// each segment's ranges no DMA may be given. Bus mastering goes off on every
// function that nothing inherits. False: there is no table to read.
bool discover(struct machine *m, uint64_t rsdp);
struct segment *segment_of(struct machine *m, uint16_t number);

// Reads the records, matches every function and starts a driver for each bound
// one, restarting it as the supervision library says. After discover.
bool drivers_start(struct machine *m, struct dispatcher *loop, struct nodetree *tree);
// Block drivers say what they would write and write nothing (M07-1 §3.3).
// Before drivers_start.
void drivers_dry_disks(void);
// ctl "restart NAME", NAME as under dev/<class>/.
bool drivers_restart(const char *name);
#if VX_DEBUG
// DRV_STRAY to every ready driver: for a board, where nothing outside can name one.
void drivers_stray_all(void);
#endif
// Every driver quiesced and ended for good, for a warm boot or power off.
void drivers_shutdown(void);
#if VX_DEBUG
// ctl "hang NAME" and "stall NAME", a test's: DRV_HANG and DRV_STALL (§5).
bool drivers_fault(const char *name, uint64_t bit);
// The device is removed, as its bus would report it (debug).
bool drivers_unplug(const char *name);
// The driver is ended without being asked to stop (debug).
bool drivers_kill(const char *name);
#endif
// What status says of function i: " service=NAME state=STATE", or "".
void drivers_describe(size_t i, char *out, size_t size);

#if VX_DEBUG
// The trace clock self-test (tracecheck.c).
bool trace_clock_check(struct handle lease);
#endif
