// The C ABI between the kernel's assembly (kernel/arch/arm64/*.S) and its Swift [BM].
// Anything Swift cannot say (system registers, hvc, MMIO that must not be elided) is here.
#pragma once
#include <stdint.h>

#if defined(__x86_64__)
// amd64's machine helpers (kernel/arch/amd64/arch.S).
void arch_outb(uint16_t port, uint8_t value);
void arch_outw(uint16_t port, uint16_t value);
uint8_t arch_inb(uint16_t port);
void arch_zero_page(uint64_t physical);
void arch_halt(void) __attribute__((noreturn));
// Warm boot (arch/amd64/warm.S): replaces this kernel with the segments the control page lists; core 0 only, the others halted.
void arch_warm_enter(uint64_t control) __attribute__((noreturn));
void arch_warm_park_install(void);
void arch_warm_park(uint64_t halted_word) __attribute__((noreturn));
uint64_t arch_boot_pdpt(void);                  // the boot PDPT (1 GiB pages), the direct map's
uint64_t arch_boot_pml4(void);
uint64_t arch_dmap_pool(void);                  // 64 zeroed pages for the direct map's tables
void arch_tlb_flush_all(void);
void arch_invlpg(uint64_t address);
void arch_set_cr3(uint64_t root);
uint64_t arch_rdtsc(void);
void arch_pause(void);
void arch_clflush_range(uint64_t address, uint64_t length);   // clflush every 64-byte line of the range, then mfence (a reset drops the caches unwritten)
uint64_t arch_ap_blob_start(void);
uint64_t arch_ap_blob_end(void);
uint64_t arch_ap_protected_offset(void);
uint64_t arch_ap_long_offset(void);
uint64_t arch_ap_entry(void);
uint64_t arch_apstack_top(uint64_t core);
void arch_idle(void);
uint64_t arch_mc_blob_start(void);
uint64_t arch_mc_blob_end(void);
uint64_t arch_mc_hz_offset(void);
void arch_mmio_write32(uint64_t address, uint32_t value);
uint32_t arch_mmio_read32(uint64_t address);
void arch_wrmsr(uint64_t msr, uint64_t value);
void arch_fp_save(uint64_t area);     // a thread's FP/SIMD state out of, and back into, the registers
void arch_fp_restore(uint64_t area);
uint64_t arch_rdmsr(uint64_t msr);
uint32_t arch_cpuid_ecx1(void);
uint64_t arch_xsave_bytes(void);                 // what xsave writes with this core's XCR0
uint64_t arch_thr_blob_start(void);
uint64_t arch_thr_blob_end(void);
void arch_sync_icache(uint64_t address, uint64_t length);
uint64_t arch_abi_blob_start(void);
uint64_t arch_abi_blob_end(void);
uint64_t arch_vm_blob_start(void);
uint64_t arch_vm_blob_end(void);
uint64_t arch_cr2(void);
void arch_cpu_init(uint64_t core);                // this core's GDT, TSS, IDT, GS and `syscall` MSRs
void arch_idt_init(void);                       // the IDT, once
uint64_t arch_core_index(void);
void arch_run_frame(uint64_t frame);            // leaves for user mode on a frame; returns when arch_leave_user runs
void arch_run_user(uint64_t entry, uint64_t user_sp);
void arch_leave_user(void) __attribute__((noreturn));
// The random source (core/Random.swift): 1 with a value stored in *out, 0 if the instruction gave none.
uint64_t arch_rdrand(uint64_t *out);
uint64_t arch_rdseed(uint64_t *out);
uint32_t arch_cpuid_ebx7(void);                  // CPUID.(7,0):EBX (0 without leaf 7)
uint64_t arch_tss(uint64_t core);              // that core's TSS, with its I/O permission bitmap at +104 (core/IoPorts.swift)
uint64_t arch_ioport_state(uint64_t core);     // that core's 64 bytes of I/O port state
uint64_t arch_random_state(void);               // 64 zeroed bytes kept across Kernel.boot
#else

uint64_t arch_core_index(void);                 // MPIDR_EL1.Aff0 (QEMU virt: the cpu number)
uint64_t arch_midr(void);                       // MIDR_EL1: the core type
uint64_t arch_mpidr(void);
uint64_t arch_cntfrq(void);                     // CNTFRQ_EL0, Hz
uint64_t arch_cntvct(void);                     // CNTVCT_EL0, after an isb
uint64_t arch_current_el(void);
void arch_mmio_write32(uint64_t address, uint32_t value);
uint32_t arch_mmio_read32(uint64_t address);
void arch_mmio_write64(uint64_t address, uint64_t value);
uint64_t arch_mmio_read64(uint64_t address);
void arch_wfe(void);
void arch_sev(void);
void arch_halt(void) __attribute__((noreturn));
void arch_panic_without_stack(void) __attribute__((noreturn));   // the panic test: a fault while sp points nowhere (start.S)
// Warm boot (arch/arm64/warm.S): replaces this kernel with the segments the control page lists; core 0 only, the others off.
void arch_warm_enter(uint64_t control) __attribute__((noreturn));
// PSCI over hvc (QEMU virt, no EL2/EL3 of its own). Returns the PSCI status.
int64_t arch_psci_cpu_on(uint64_t mpidr, uint64_t entry, uint64_t context);
void arch_psci_system_off(void) __attribute__((noreturn));
int64_t arch_psci_call(uint64_t fn, uint64_t a1, uint64_t a2);
// The address of the secondary-core entry (`_start`): PSCI CPU_ON enters there.
uint64_t arch_entry_address(void);

// Milestone 2: a user program at EL0 in the shared identity map.
uint64_t arch_user_blob_start(void);            // the blob's load image, inside the kernel
uint64_t arch_user_blob_end(void);
void arch_sync_icache(uint64_t address, uint64_t length);
uint64_t arch_ctr(void);
void arch_code_barrier(void);
void arch_clean_code(uint64_t from, uint64_t to, uint64_t step);
void arch_invalidate_code(uint64_t from, uint64_t to, uint64_t step);
void arch_invalidate_code_all(void);
void arch_enter_user(uint64_t entry, uint64_t user_sp) __attribute__((noreturn));

// Milestone 3.
void arch_resume(uint64_t *frame) __attribute__((noreturn));
void arch_set_ttbr0(uint64_t value);
void arch_set_tpidr_el0(uint64_t value);
void arch_fp_save(uint64_t area);     // a thread's FP/SIMD state out of, and back into, the registers
void arch_fp_restore(uint64_t area);
uint64_t arch_client_blob_start(void);
uint64_t arch_client_blob_end(void);
uint64_t arch_s5_client_start(void);
uint64_t arch_s5_client_end(void);
uint64_t arch_client_short_blob_start(void);
uint64_t arch_client_short_blob_end(void);
uint64_t arch_server_blob_start(void);
uint64_t arch_server_blob_end(void);
void arch_tlb_flush_all(void);
uint64_t arch_cntvct_fast(void);
uint64_t arch_idle_blob_start(void);
uint64_t arch_idle_blob_end(void);
uint64_t arch_load_client_start(void);
uint64_t arch_load_client_end(void);
void arch_zero_page(uint64_t physical);
void arch_copy_page(uint64_t to, uint64_t from);
uint64_t arch_far(void);
void arch_dsb_ishst(void);
void arch_tlb_flush_asid(uint64_t asid);
uint64_t arch_wide_asids(void);
uint64_t arch_fault_client_start(void);
uint64_t arch_fault_client_end(void);

// Milestone 7.
void arch_wfi(void);
void arch_gic_cpu_enable(void);
uint64_t arch_gic_ack(void);
void arch_gic_end(uint64_t id);
void arch_sgi(uint64_t mpidr);

// S6's board leg: cache maintenance by address range, and a full barrier before a doorbell.
void arch_dc_cvac(uint64_t address, uint64_t length);
void arch_dc_ivac(uint64_t address, uint64_t length);
void arch_dsb_sy(void);

// Slice 2: the direct map. The boot level-1 table, and a pool of 16 zeroed pages for level-2 tables (4096 bytes each).
uint64_t arch_l1_table(void);
uint64_t arch_dmap_pool(void);

// Slice 3b: a program at EL0 that returns to the caller when it ends (arch_leave_user, from its exception).
void arch_run_user(uint64_t entry, uint64_t user_sp);
void arch_leave_user(void) __attribute__((noreturn));
uint64_t arch_abi_blob_start(void);
uint64_t arch_abi_blob_end(void);
void arch_tlbi_va(uint64_t operand);
uint64_t arch_vm_blob_start(void);
uint64_t arch_vm_blob_end(void);
void arch_run_frame(uint64_t frame);
void arch_timer_arm(uint64_t count);             // fires when the virtual counter reaches `count`
void arch_timer_stop(void);
void arch_el0_counter(void);                    // lets EL0 read the counter (this core)
uint64_t arch_thr_blob_start(void);
uint64_t arch_thr_blob_end(void);
uint64_t arch_timer_enabled(void);
uint64_t arch_timer_due(void);
uint64_t arch_mc_blob_start(void);
uint64_t arch_mc_blob_end(void);
// The random source (core/Random.swift): 1 with RNDR's value stored in *out, 0 if it gave none; ID_AA64ISAR0_EL1.
uint64_t arch_rndr(uint64_t *out);
uint64_t arch_isar0(void);
uint64_t arch_random_state(void);               // 64 zeroed bytes kept across Kernel.boot
#endif
