// SPDX-License-Identifier: BSD-2-Clause
// The system call (M01-1 §3.1): one inline-assembly function for every shape.
#pragma once
#include <abi/abi.h>

struct vx_result {
    uint32_t status;
    uint64_t r1, r2, r3, r4;
};

// In a hosted build (tests) there is no kernel to call: a fake supplies this
// (lib/sysfake).
#if __STDC_HOSTED__
struct vx_result vx_call(enum vx_op op, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                         uint64_t a4, uint64_t a5);
#else
static inline struct vx_result vx_call(enum vx_op op, uint64_t a0, uint64_t a1, uint64_t a2,
                                       uint64_t a3, uint64_t a4, uint64_t a5)
{
#if defined(__aarch64__)
    register uint64_t x0 __asm__("x0") = a0;
    register uint64_t x1 __asm__("x1") = a1;
    register uint64_t x2 __asm__("x2") = a2;
    register uint64_t x3 __asm__("x3") = a3;
    register uint64_t x4 __asm__("x4") = a4;
    register uint64_t x5 __asm__("x5") = a5;
    register uint64_t x8 __asm__("x8") = op;
    __asm__ volatile("svc #0"
                     : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4)
                     : "r"(x5), "r"(x8)
                     : "memory");
    return (struct vx_result){(uint32_t)x0, x1, x2, x3, x4};
#else
    uint64_t rax = op, rdi = a0, rsi = a1, rdx = a2;
    register uint64_t r10 __asm__("r10") = a3;
    register uint64_t r8 __asm__("r8") = a4;
    register uint64_t r9 __asm__("r9") = a5;
    __asm__ volatile("syscall"
                     : "+a"(rax), "+D"(rdi), "+S"(rsi), "+d"(rdx), "+r"(r8)
                     : "r"(r10), "r"(r9)
                     : "rcx", "r11", "memory");
    return (struct vx_result){(uint32_t)rax, rdi, rsi, rdx, r8};
#endif
}
#endif
