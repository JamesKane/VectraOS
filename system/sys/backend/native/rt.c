// The C symbols the compiler and Embedded Swift's runtime call from user programs (memcpy and its kin). C because they are the compiler's
// own calls and must not be compiled into calls to themselves (-fno-builtin).
typedef unsigned long size_t;
void *memcpy(void *d, const void *s, size_t n) { unsigned char *a = d; const unsigned char *b = s; while (n--) *a++ = *b++; return d; }
void *memmove(void *d, const void *s, size_t n) {
    unsigned char *a = d; const unsigned char *b = s;
    if (a < b) { while (n--) *a++ = *b++; } else { a += n; b += n; while (n--) *--a = *--b; }
    return d;
}
void *memset(void *d, int c, size_t n) { unsigned char *a = d; while (n--) *a++ = (unsigned char)c; return d; }
int memcmp(const void *x, const void *y, size_t n) {
    const unsigned char *a = x, *b = y;
    while (n--) { if (*a != *b) return *a - *b; a++; b++; }
    return 0;
}

// Atomics on a 32-bit word at `a` (the floor's locks, on addr_wait) and the counter the support page describes: C because Swift's own
// atomics need a typed storage cell, and these take the address of a word the kernel also waits on.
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

// The static area the heap uses until the program knows its Domain: 128 KiB of zeroed memory in the image (.bss).
static unsigned long boot_heap[16384];
unsigned long ath_boot_heap(void) { return (unsigned long)boot_heap; }

// Device registers and DMA ordering (system/sys/api/Hardware.swift, drivers/devmgr/pci): one access of the register's own width, which Swift cannot promise,
// and a full fence between a ring's entry and the index that publishes it.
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
void ath_dma_barrier(void) { __atomic_thread_fence(__ATOMIC_SEQ_CST); }

/* The two libm calls Embedded Swift emits for Float rounding where the target has no rounding instruction (amd64's
 * baseline); the floats the desktop rounds are far below 2^23, so truncating through int32 is exact. */
float ceilf(float x) {
    if (!(x > -8388608.0f && x < 8388608.0f)) return x;
    float t = (float)(int)x;
    return t < x ? t + 1.0f : t;
}

float roundf(float x) {
    if (!(x > -8388608.0f && x < 8388608.0f)) return x;
    return x < 0.0f ? -(float)(int)(-x + 0.5f) : (float)(int)(x + 0.5f);
}
