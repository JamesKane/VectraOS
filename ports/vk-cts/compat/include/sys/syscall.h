// SPDX-License-Identifier: BSD-3-Clause
// vk-cts compat (vk-cts(8)): <sys/syscall.h>, which the CTS includes for the CPU affinity call it makes on Linux.
// There is no such call here: syscall (compat.c) says ENOSYS, and the CTS counts CPUs by sysconf instead.
#pragma once
#define __NR_sched_getaffinity 123
#ifdef __cplusplus
extern "C" {
#endif
long syscall(long number, ...);
#ifdef __cplusplus
}
#endif
