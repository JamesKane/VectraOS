// SPDX-License-Identifier: BSD-2-Clause
// The panic quiesce list (kernel §3.7): register writes that stop devices,
// given by the device manager and made by a dying kernel. At most
// QUIESCE_SETS sets of VX_QUIESCE_OPS_MAX, one a window. A set goes with its
// window. Replay takes no lock and allocates nothing.
#pragma once
#include <abi/abi.h>
#include <kbase/window.h>

#define QUIESCE_SETS 128
// All polls of a replay together (M01-1).
#define QUIESCE_POLL_NS UINT64_C(20000000)

// count 0 removes w's set. VX_OK, VX_INVALID (a bad operation, or a window that
// is not device registers), VX_LIMIT (no set free, or count too large) or
// VX_NO_MEMORY.
uint32_t quiesce_register(struct window *w, const struct vx_quiesce_op *ops, uint32_t count);
// The window is going.
void quiesce_remove(const struct window *w);
// The window's last handle has gone but not its lease: the set is kept.
void quiesce_orphan(const struct window *w);
// At panic, the other cores stopped. How many sets ran.
uint32_t quiesce_replay(void);
void quiesce_reset(void); // tests
