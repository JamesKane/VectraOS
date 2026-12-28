// SPDX-License-Identifier: BSD-2-Clause
// Fault calls (kernel §4.3, M02-1 §4.1): a fault the kernel cannot fill becomes
// a call on the domain's fault endpoint, and the reply's tag says what becomes
// of the thread. With no endpoint, or a call that is lost, the domain ends with
// VX_END_FAULT | address.
#pragma once
#include <stdint.h>

// The current thread faulted: kind is enum vx_fault_kind, access one VX_MAP_* or
// 0. On return the thread is blocked on its fault call, or its domain is ending.
void fault_deliver(uint32_t kind, uint64_t va, unsigned access, uint64_t pc);
