// SPDX-License-Identifier: BSD-3-Clause

// swift_bridgeObjectRetain and swift_bridgeObjectRetain_n, for Embedded
// Swift's programs and libraries, in place of the toolchain's (weak symbols,
// which these override).
//
// The compiler takes them to return their argument, and goes on with what
// they returned. Swift 6.4's Embedded runtime returns the object without
// its spare bits, and for a short String those say that it is short and how
// long: it was then read as a large one, of a senseless length or address.
// Which reads are hit changes with what the optimizer inlines.
//
// C, since they are names of Swift's own runtime, which a Swift module
// has definitions of already. Linked by croi_user_program and
// croi_user_library (cmake/CroiUser.cmake) and by kernel/tools/build-user.sh,
// and not in the floor's archive: tier 1's programs have the whole runtime,
// whose own is right.

#include <stdint.h>

/// An object's header in Embedded Swift's runtime: its type, then its count.
struct Object {
  const void *metadata;
  _Atomic uintptr_t references;
};

/// The bits of a String's object that aren't its address, as the toolchain's own masks them, but for the top one: with that set there is
/// nothing to count.
static const uintptr_t spare = 0x7000000000000007u, uncounted = (uintptr_t)1 << 63;

__attribute__((visibility("hidden"))) void *swift_bridgeObjectRetain_n(void *object, uint32_t n) {
  uintptr_t bits = (uintptr_t)object;
  struct Object *o = (struct Object *)(bits & ~spare);
  if (bits & uncounted || !o) return object;
  // All ones but the top bit: an object that is never let go (static data).
  if ((__c11_atomic_load(&o->references, __ATOMIC_RELAXED) | uncounted) == UINTPTR_MAX) return object;
  __c11_atomic_fetch_add(&o->references, n, __ATOMIC_RELAXED);
  return object;
}

__attribute__((visibility("hidden"))) void *swift_bridgeObjectRetain(void *object) { return swift_bridgeObjectRetain_n(object, 1); }
