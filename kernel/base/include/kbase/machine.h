// SPDX-License-Identifier: BSD-2-Clause
// What the portable core asks of an arch, or of the host model that the tests
// run it on (kernel §2.7).
#pragma once
#include <stddef.h>
#include <stdint.h>

#define PAGE_SIZE 4096u

// Access of a page-table entry.
#define PT_READ 1u
#define PT_WRITE 2u
#define PT_EXEC 4u

enum pt_type : uint8_t {
    PT_NORMAL,
    PT_UNCACHED,
    PT_DEVICE,
    PT_COMBINE, // write-combining: read back as PT_UNCACHED or PT_DEVICE
};

// The Trap functions this machine has, a bit (1 << function) each, probe not
// among them.
uint32_t machine_trap_functions(void);
// Stops the other cores, runs the quiesce list, and powers off or resets. It
// returns only on a host.
void machine_power_down(bool off);
// The warm boot trap function (kernel §4.5): loads what `req` names out of the
// caller's memory and starts it. Returns only on failure, having changed
// nothing, or VX_OK for a check or for a host.
struct domain;
struct vx_warm_boot;
uint32_t machine_warm_boot(struct domain *caller, const struct vx_warm_boot *req);

// A page of device registers, mapped for the kernel from now on, or null.
void *machine_device_page(uint64_t pa);
// Where the kernel sees a physical address that is memory.
void *machine_phys(uint64_t pa);
// The physical address behind a pointer that machine_phys gave.
uint64_t machine_pa(const void *p);
// The number of the running core, below VX_CORES_MAX.
unsigned machine_core(void);
// One turn of a spin: serves requests other cores have made of this one.
void machine_spin(void);

struct space;

// Every other core drops all its translations and loads its root anew before it
// runs user code again; returns when they have dropped them.
void machine_flush_all_cores(void);

// The raw counter, as the support page states its frequency.
uint64_t machine_ticks(void);

// ---- page tables: the hardware's format ----

unsigned machine_pt_levels(void); // 3 or 4; level 0 is the root
// Root entries below this belong to the user; the rest are the kernel's, which
// every root shares.
unsigned machine_pt_user_entries(void);
void machine_pt_root_init(uint64_t root);
uint64_t machine_pte_table(uint64_t pa);
uint64_t machine_pte_leaf(uint64_t pa, unsigned access, enum pt_type type, bool user);
bool machine_pte_present(uint64_t pte);
uint64_t machine_pte_address(uint64_t pte);
unsigned machine_pte_access(uint64_t pte);
enum pt_type machine_pte_type(uint64_t pte);

// New entries become visible to the table walker.
void machine_pt_commit(void);
// Returns when no core can use an old translation of these user pages. asid and
// cores are the space's.
void machine_tlb_flush(struct space *space, uint64_t va, uint64_t pages);
// Cleans and invalidates the frame at pa to the point of coherency, for memory
// that is mapped uncached.
void machine_cache_flush(uint64_t pa);
// The page at pa will be executed: makes instruction fetch see its bytes.
void machine_code_publish(uint64_t pa);
// Every core running the space serialises before it runs user code again.
void machine_sync_cores(struct space *space);

// ---- user registers: the hardware's frame, read through the seam ----

struct user_regs {
    uint64_t r[34];
};

uint64_t machine_reg_number(const struct user_regs *regs); // the system call's
uint64_t machine_reg_arg(const struct user_regs *regs, unsigned i);
void machine_reg_set_arg(struct user_regs *regs, unsigned i, uint64_t value);
// The status and the four results (M01-1 §3.1).
void machine_reg_result(struct user_regs *regs, uint32_t status, const uint64_t result[4]);
// Backs the program counter over the system call, so that it runs again.
void machine_reg_rewind(struct user_regs *regs);
// A fault call's verdict and its message.
void machine_reg_set_pc(struct user_regs *regs, uint64_t pc);
uint64_t machine_reg_sp(const struct user_regs *regs);
uint64_t machine_reg_pc(const struct user_regs *regs);
// A debugger's view: struct vx_regs_arm64 or _amd64, of machine_regs_size bytes,
// at most VX_REGS_MAX. Setting never yields privileged state: status bits are
// forced, and a program counter, stack or thread pointer outside the user window
// becomes 0.
#define VX_REGS_MAX 280
size_t machine_regs_size(void);
void machine_regs_get(const struct user_regs *regs, uint64_t tls, void *out);
void machine_regs_set(struct user_regs *regs, uint64_t *tls, const void *in);
// A new thread: registers zero but the entry, stack and argument.
void machine_reg_init(struct user_regs *regs, uint64_t entry, uint64_t sp, uint64_t arg);

// ---- time and other cores ----

uint64_t machine_now(void); // nanoseconds on the counter clock
// Interrupt this core at `ns`, or never for UINT64_MAX.
void machine_timer_set(uint64_t ns);

// The thread pointer of the running thread.
void machine_tls_load(uint64_t value);

// FP and vector state, FP_BYTES of it, 64-byte aligned.
void machine_fp_init(void *area);
void machine_fp_save(void *area);
void machine_fp_load(const void *area);
void machine_kick(unsigned core);

// Loads the space's root, or with null the root that holds the kernel only. The
// core joins the cores running it before, and leaves the one before after.
void machine_space_switch(struct space *space);
// No core runs it and it is about to be freed: its translations go.
void machine_space_retire(struct space *space);

// ---- message interrupts ----
struct vx_vector;
// Called under one lock (line.c); the arch calls line_message_arrived for each
// it takes. A message has a number below machine_msi_slots.
#define MSI_SLOTS 252

// 0 if this machine delivers none.
uint32_t machine_msi_slots(void);
// Lets the requester (segment<<16 | bdf) raise the message, on the core; *out
// is what its driver writes into the device. VX_OK, VX_UNSUPPORTED (no way
// from that requester), VX_LIMIT or VX_NO_MEMORY.
uint32_t machine_msi_open(uint32_t requester, uint32_t slot, unsigned core, struct vx_vector *out);
uint32_t machine_msi_move(uint32_t slot, unsigned core, struct vx_vector *out);
// It no longer arrives, nor is one pending.
void machine_msi_close(uint32_t slot);

// ---- wired interrupt lines ----
// Called under one lock (line.c); the arch calls line_arrived for each it takes.

bool machine_line_valid(uint32_t number);
// Routes it to the core with the trigger and polarity of VX_LINE_*, masked.
// VX_OK or VX_LIMIT.
uint32_t machine_line_open(uint32_t number, uint32_t flags, unsigned core);
void machine_line_mask(uint32_t number, bool masked);
// Masked for good, until opened again.
void machine_line_close(uint32_t number);
// VX_OK, or VX_BUSY while it cannot be moved.
uint32_t machine_line_steer(uint32_t number, unsigned core);

// Whether a device with no IOMMU in front sees the caches.
bool machine_dma_coherent(void);
// Orders writes to memory before what follows is seen by a device, and reads of
// a device's indices before the memory they cover.
void machine_dma_barrier(void);

// ---- I/O ports ----
// An arch with them gives each thread its domain's bitmap (ports.h) before it
// runs, anew when the generation has changed.

bool machine_has_ports(void);
// Some of the range is the kernel's: the console, power, reset, PCI
// configuration or the interrupt controllers it has masked.
bool machine_ports_kernel(uint32_t base, uint32_t count);
