// SPDX-License-Identifier: BSD-3-Clause

// What every program's Sys has beneath it, with the floor or without:
// atomics on a word the kernel also waits on (words.c), a futex mutex on
// addr_wait, and the counter. The rest differs, and is one of two: the
// floor's (backend/floor), or, for a program linked without it
// (kernel-athanor/tools/build-user.sh), backend/bare's.

@_extern(c, "ath_cas32") public func ath_cas32(_ a: UInt64, _ expected: UInt32, _ desired: UInt32) -> UInt32
@_extern(c, "ath_xchg32") public func ath_xchg32(_ a: UInt64, _ v: UInt32) -> UInt32
@_extern(c, "ath_add32") public func ath_add32(_ a: UInt64, _ v: UInt32) -> UInt32
@_extern(c, "ath_load32") public func ath_load32(_ a: UInt64) -> UInt32
@_extern(c, "ath_add64") public func ath_add64(_ a: UInt64, _ v: UInt64) -> UInt64
@_extern(c, "ath_load64") public func ath_load64(_ a: UInt64) -> UInt64
@_extern(c, "ath_counter") public func ath_counter() -> UInt64

// MARK: lock (Drepper's three-state futex mutex: 0 free, 1 held, 2 held with waiters)

public func lock(_ a: UInt64) {
    var c = ath_cas32(a, 0, 1)
    if c == 0 { return }
    if c != 2 { c = ath_xchg32(a, 2) }
    while c != 0 {
        _ = sys(Call.addrWait, a, 2, 0, 0)
        c = ath_xchg32(a, 2)
    }
}

public func unlock(_ a: UInt64) { if ath_xchg32(a, 0) == 2 { _ = sys(Call.addrWake, a, 1) } }

// MARK: time (the support page: word 2 is the counter's rate, word 3 its kind)

public func counterHz() -> UInt64 { load64(supportPage + 16) }
public func counterNow() -> UInt64 { ath_counter() }
