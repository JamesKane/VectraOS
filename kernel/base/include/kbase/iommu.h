// SPDX-License-Identifier: BSD-2-Clause
// DMA streams (kernel §3.7; M04-2): a device's view of memory. Behind an IOMMU
// unit it is an address space of its own; with none in front it is unconfined,
// and attach pins pages and answers where they are.
#pragma once
#include <kbase/binding.h>
#include <kbase/lease.h>
#include <kbase/memory.h>
#include <stdatomic.h>

// An IORT's, and one for what it failed to say.
#define IOMMU_UNITS 9
#define IOMMU_CLAIMS 128 // live and orphaned streams
#define STREAM_SIDS 8
#define STREAM_PAGES 512 // an attach
#define STREAM_STEP 64   // pages a step
#define STREAM_FAULTS 16
#define IOMMU_EXCLUDED 32 // windows a segment
#define IOMMU_SEGMENTS 4
#define IOMMU_RESERVED 32 // reserved ranges, and reserved stream ids, a unit

// ---- the backend (M04-2 §3.1) ----

// A leaf's kind, for map.
#define IOMMU_WRITE 1u    // the device may write
#define IOMMU_UNCACHED 2u // not through the cache
#define IOMMU_DEVICE 4u   // a device's registers

enum iommu_sync { IOMMU_PENDING, IOMMU_DONE, IOMMU_WEDGED };

struct iommu_unit;

// Called with no lock of the core's held but the ones named.
struct iommu_ops {
    // With none, before a stream id is first set: whatever the unit's table
    // needs for it. VX_OK, VX_UNSUPPORTED, VX_LIMIT or VX_NO_MEMORY. May be
    // null.
    uint32_t (*prepare)(void *self, uint32_t sid);
    // Under the stream's lock. A translation of its own: VX_OK, VX_LIMIT,
    // VX_BUDGET or VX_NO_MEMORY. Its tables are charged to payer.
    uint32_t (*domain_new)(void *self, struct account *payer, void **domain);
    void (*domain_free)(void *self, void *domain);
    // Under the stream's lock: n <= STREAM_STEP entries, seen by the unit on
    // return. VX_OK, VX_BUDGET or VX_NO_MEMORY, having mapped none.
    uint32_t (*map)(void *self, void *domain, uint64_t iova, const uint64_t *pa, uint32_t n,
                    uint32_t flags);
    // Under the stream's lock, before any id points at the domain: maps the
    // reserved ranges of all n ids into it. VX_OK, VX_BUDGET or VX_NO_MEMORY.
    // May be null.
    uint32_t (*claim)(void *self, void *domain, const uint32_t *sids, uint32_t n);
    // Under the unit's lock. Holds n command slots, or says there are none yet.
    bool (*reserve)(void *self, uint32_t n);
    // Under the unit's lock, into reserved slots: unmap clears entries and
    // queues the invalidation (one slot a page, or one for all past 32), set
    // points a stream id at a domain, or with null back to its reserved ranges,
    // at nothing if it has none (one slot).
    void (*unmap)(void *self, void *domain, uint64_t iova, uint32_t n);
    void (*set)(void *self, uint32_t sid, void *domain);
    // Under the unit's lock, one slot: every translation the unit kept of the
    // domain's goes.
    void (*invalidate)(void *self, void *domain);
    // Under the unit's lock, into a reserved slot: a sync is queued; its number.
    uint64_t (*flush)(void *self);
    enum iommu_sync (*flushed)(void *self, uint64_t seq);
    // With no lock held: what the unit has queued of faults goes to
    // iommu_fault, as far as a bounded step reaches. May be null.
    void (*drain)(void *self);
};

struct iommu_unit {
    struct lock lock; // rank 45
    const struct iommu_ops *ops;
    void *self;
    bool up, coherent, wedged; // wedged: under the lock, never cleared
    uint32_t index;
    struct list_node pending; // records awaiting their sync, under the lock
    struct work_node job;
    bool job_queued; // under the lock
    uint64_t bits;   // of an output address
    // Reserved ranges behind the unit: no attach is given an address in one.
    // Set before the first stream.
    struct vx_range reserved[IOMMU_RESERVED];
    uint32_t reserved_count;
};

// ---- found at boot ----

// VX_LIMIT past IOMMU_UNITS.
uint32_t iommu_add_unit(const struct iommu_ops *ops, void *self, bool up, bool coherent,
                        unsigned bits, struct iommu_unit **out);
// A range no stream of the unit is given as an attachment's address. VX_LIMIT
// past IOMMU_RESERVED.
uint32_t iommu_reserve_range(struct iommu_unit *u, uint64_t base, uint64_t length);
// PCI requesters [first, first + count) of a segment (segment<<16 | bdf) reach
// the unit as sid_base onwards.
uint32_t iommu_route_pci(uint32_t first, uint32_t count, struct iommu_unit *u, uint32_t sid_base);
// Every identity nothing else routes is behind u.
void iommu_route_rest(struct iommu_unit *u);
// The page devices write message interrupts to: every translation has it, at
// its own address. Before the first stream.
void iommu_set_doorbell(uint64_t pa);
uint32_t iommu_route_named(const char *name, struct iommu_unit *u, const uint32_t *sids,
                           uint32_t n);

// ---- streams ----

struct stream;
struct attachment;

void stream_register(void);
// VX_OK, VX_INVALID, VX_NO_RIGHTS (identity not in the lease), VX_BUSY (not
// free), VX_UNSUPPORTED (unit not up, or a PCI segment not declared), VX_LIMIT,
// VX_REVOKED, VX_BUDGET or VX_NO_MEMORY.
uint32_t stream_new(struct account *payer, struct lease *l, const struct vx_dma_identity *id,
                    struct stream **out);
// The bridge windows of a PCI segment, never given as device addresses. VX_OK,
// VX_BUSY (declared, or a stream on it exists), VX_INVALID or VX_LIMIT.
uint32_t stream_exclude(uint32_t segment, const struct vx_range *ranges, uint32_t n);
// VX_OK, VX_BUSY (something attached) or VX_INVALID (nothing left).
// Whether a device of s that no unit is in front of can use the physical range.
bool stream_reaches(struct stream *s, uint64_t base, uint64_t length);
uint32_t stream_reach(struct stream *s, uint64_t base, uint64_t length);
// info: a = flags (1 confined, 2 coherent), b = the unit's number or all ones.
void stream_info(struct stream *s, uint64_t *a, uint64_t *b);
// Ended by destroy: its holder states that an unconfined device is stopped.
void stream_destroy(struct stream *s);
bool stream_gone(const struct stream *s);

// An attach: begin, then steps until done. The record is the caller's to finish
// with commit or abort; it holds m and counts as a call on s.
uint32_t stream_attach_begin(struct stream *s, struct memory *m, uint64_t offset, uint64_t pages,
                             uint32_t direction, struct account *payer, struct attachment **out);
// Takes and pins pages up to (not including) page upto of the attach: VX_OK,
// VX_INVALID (past the size, a hole in paged memory, a frame outside the reach
// or past what the unit can name), VX_BUDGET, VX_NO_MEMORY, or WAIT_BLOCKED on
// a busy page: call again.
uint32_t stream_attach_take(struct attachment *r, uint64_t upto);
// Maps the frames given since the last map: VX_OK, VX_REVOKED, VX_INVALID (a
// frame the unit or reach cannot name), VX_BUDGET or VX_NO_MEMORY.
uint32_t stream_attach_map(struct attachment *r);
// Behind a unit, the one device address; else the frame of page i.
bool stream_confined(const struct attachment *r);
uint64_t stream_attach_address(const struct attachment *r, uint64_t i);
void stream_attach_commit(struct attachment *r);
// Never waits and never unpins: the stream's job does.
void stream_attach_abort(struct attachment *r);

// Begins a detach: VX_OK with *out held for the caller, VX_INVALID, VX_REVOKED.
uint32_t stream_detach_begin(struct stream *s, uint64_t address, uint64_t pages,
                             struct attachment **out);
// VX_OK and the record let go once it is finished, VX_TIMED_OUT (the unit is
// wedged; let go, the pages stay), or WAIT: call again.
#define STREAM_WAIT UINT32_MAX
uint32_t stream_detach_wait(struct attachment *r);
void stream_detach_abort(struct attachment *r);

// Signals raised when a fault is recorded. bits 0 unbinds. VX_OK, VX_LIMIT,
// VX_BUDGET or VX_NO_MEMORY.
uint32_t stream_notify(struct stream *s, struct weak signal, uint64_t bits);
// Takes up to max of the faults recorded, oldest first; returns how many.
uint32_t stream_faults(struct stream *s, struct vx_stream_fault *out, uint32_t max);
// From a unit's event queue, with no lock held.
void iommu_fault(struct iommu_unit *u, uint32_t sid, uint64_t address, uint32_t direction,
                 uint32_t kind, uint64_t now);

// ---- warm boot (M04-2 §4.8) ----

// No stream is made and nothing attached from here until resume, and VX_OK only
// if no device can still reach memory: no orphaned stream, no stream with no
// unit in front, no wedged unit. VX_BUSY, and nothing latched, otherwise.
uint32_t iommu_warm_begin(void);
void iommu_warm_resume(void);

void iommu_reset(void); // tests
