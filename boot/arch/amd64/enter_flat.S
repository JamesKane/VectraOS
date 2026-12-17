// amd64 entry for a kernel that runs flat (the Athanor profile, Loader/AthanorProfile.swift): linked at the address it is loaded at,
// entered on firmware's own identity-mapped tables with interrupts off; the kernel loads its own GDT and tables first thing.
// Assembly because it uses instructions Swift cannot (cli, jmp to an address in a register, in and out). The other functions are
// one-instruction accessors the profile needs before any driver runs.

.section .text.croi_arch, "ax", @progbits

// uint64_t croi_arch_mpidr(void): the boot CPU's initial APIC id (CPUID 1, EBX bits 31:24; the loader only knows the 8-bit form)
.globl croi_arch_mpidr
.type croi_arch_mpidr, @function
croi_arch_mpidr:
    push    %rbx
    mov     $1, %eax
    cpuid
    mov     %ebx, %eax
    shr     $24, %eax
    pop     %rbx
    ret
.size croi_arch_mpidr, . - croi_arch_mpidr

// uint32_t croi_arch_mmio_read32(uint64_t addr) / void croi_arch_mmio_write32(uint64_t addr, uint32_t value)
.globl croi_arch_mmio_read32
.type croi_arch_mmio_read32, @function
croi_arch_mmio_read32:
    mov     (%rdi), %eax
    ret
.size croi_arch_mmio_read32, . - croi_arch_mmio_read32

.globl croi_arch_mmio_write32
.type croi_arch_mmio_write32, @function
croi_arch_mmio_write32:
    mov     %esi, (%rdi)
    ret
.size croi_arch_mmio_write32, . - croi_arch_mmio_write32

// void croi_arch_outb(uint16_t port, uint8_t value) / uint8_t croi_arch_inb(uint16_t port)
.globl croi_arch_outb
.type croi_arch_outb, @function
croi_arch_outb:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %al, %dx
    ret
.size croi_arch_outb, . - croi_arch_outb

.globl croi_arch_inb
.type croi_arch_inb, @function
croi_arch_inb:
    mov     %edi, %edx
    xor     %eax, %eax
    in      %dx, %al
    ret
.size croi_arch_inb, . - croi_arch_inb

// [[noreturn]] void croi_arch_enter_flat(uint64_t entry): interrupts off, rdi = 0, jump.
.globl croi_arch_enter_flat
.type croi_arch_enter_flat, @function
croi_arch_enter_flat:
    cli
    mov     %rdi, %rax
    xor     %edi, %edi
    jmp     *%rax
.size croi_arch_enter_flat, . - croi_arch_enter_flat
