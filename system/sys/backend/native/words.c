// What Sys calls that Swift can't write: atomics on a 32-bit word at `a` (its locks, on addr_wait) and on 64-bit ones, which Swift's own
// atomics can't do at an address, only in a typed cell; the counter the support page describes; and one access of a device register's own
// width, which Swift cannot promise (system/sys/api/Hardware.swift, drivers/devmgr/pci), with the fence between a ring's entry and the
// index that publishes it, and the drain of the write buffers behind a frame's last pixels.
unsigned ath_cas32(unsigned long a, unsigned expected, unsigned desired) {
    __atomic_compare_exchange_n((volatile unsigned *)a, &expected, desired, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
    return expected;                         // the old value: equal to `expected` when the exchange happened
}
unsigned ath_xchg32(unsigned long a, unsigned v) { return __atomic_exchange_n((volatile unsigned *)a, v, __ATOMIC_ACQ_REL); }
unsigned ath_add32(unsigned long a, unsigned v) { return __atomic_fetch_add((volatile unsigned *)a, v, __ATOMIC_ACQ_REL); }
unsigned ath_load32(unsigned long a) { return __atomic_load_n((volatile unsigned *)a, __ATOMIC_ACQUIRE); }
unsigned long ath_add64(unsigned long a, unsigned long v) { return __atomic_fetch_add((volatile unsigned long *)a, v, __ATOMIC_ACQ_REL); }
unsigned long ath_load64(unsigned long a) { return __atomic_load_n((volatile unsigned long *)a, __ATOMIC_ACQUIRE); }
unsigned long ath_counter(void) {
#if defined(__aarch64__)
    unsigned long v; __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(v)); return v;
#else
    unsigned lo, hi; __asm__ volatile("lfence; rdtsc" : "=a"(lo), "=d"(hi)); return ((unsigned long)hi << 32) | lo;
#endif
}

unsigned long ath_mmio_read(unsigned long a, unsigned width) {
    switch (width) {
    case 1: return *(volatile unsigned char *)a;
    case 2: return *(volatile unsigned short *)a;
    case 4: return *(volatile unsigned *)a;
    default: return *(volatile unsigned long *)a;
    }
}
void ath_mmio_write(unsigned long a, unsigned width, unsigned long v) {
    switch (width) {
    case 1: *(volatile unsigned char *)a = (unsigned char)v; break;
    case 2: *(volatile unsigned short *)a = (unsigned short)v; break;
    case 4: *(volatile unsigned *)a = (unsigned)v; break;
    default: *(volatile unsigned long *)a = v; break;
    }
}
// arm64: outer shareable. The compiler's fence is dmb ish, which leaves out a device outside the CPUs' own domain, and uncached memory is outer
// shareable. The same instructions as croi_dma_barrier, which the drivers use (user/include/croi/mmio.h).
void ath_dma_barrier(void) {
#if defined(__aarch64__)
    __asm__ volatile("dmb osh" ::: "memory");
#else
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
#endif
}
// Drains the write buffers: a store to write-combining memory may stay in one for as long as nothing pushes it out.
void ath_combined_flush(void) {
#if defined(__aarch64__)
    __asm__ volatile("dsb st" ::: "memory");
#else
    __asm__ volatile("sfence" ::: "memory");
#endif
}
