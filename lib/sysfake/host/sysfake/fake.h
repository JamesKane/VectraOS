// SPDX-License-Identifier: BSD-2-Clause
// A host fake of the kernel's IPC (system §2): it is vx_call for host tests,
// over one domain and one thread. It has handles (close, attenuate, copy, info),
// endpoints, badges, calls, reply tokens and the CALL_GONE and BADGE_GONE
// notices, Signals, Doorbells, wait sets, and Memory whose map is its own bytes
// (one address space, so both ends of a session see it); every other operation
// answers UNSUPPORTED.
//
// With one thread nothing can block: a wait that would is TIMED_OUT, or
// WOULD_BLOCK on a poll. A synchronous call is answered by the endpoint's
// handler, which runs inside it.
#pragma once
#include <sys/sys.h>

// Forgets every object and handle.
void vx_fake_reset(void);

// What serves `call` on an endpoint: it receives from `endpoint` and answers.
typedef void vx_fake_server(void *ctx, struct handle endpoint);
void vx_fake_serve(struct handle endpoint, vx_fake_server *server, void *ctx);

// Handles now open, to find leaks.
unsigned vx_fake_handles(void);

// Where panic goes instead of ending the test; it must not return.
void vx_fake_on_panic(void (*hook)(void));

// First refusal of every operation: what a test stands in for that the fake
// does not have (windows, lines, streams). True: *r is the result.
typedef bool vx_fake_op(enum vx_op op, const uint64_t a[6], struct vx_result *r);
void vx_fake_on_op(vx_fake_op *hook); // cleared by vx_fake_reset
