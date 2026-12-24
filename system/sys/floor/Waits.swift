// SPDX-License-Identifier: BSD-3-Clause

// The kernel's waiting on a word (addr_wait and addr_wake) and the
// machine's shape for what runs below Sys and can't import it (td_floor.h,
// M6f): the pthreads, and tier 1's Swift runtime, whose
// Synchronization.Mutex is a futex lock.

import Synchronization
import TDNative

/// Sleeps while `*word == current`, until a wake or `deadline`, on the
/// monotonic clock (Int64.max: none): 0, TD_BAD_STATE if it already
/// differs, TD_TIMED_OUT at the deadline, or TD_BAD_ADDRESS.
@c public func td_futex_wait(_ word: UnsafeMutablePointer<UInt32>, _ current: UInt32, _ deadline: Int64) -> Int32 {
  // The kernel's 0 is no deadline; one at or before 0 has passed.
  let until = deadline == Int64.max ? 0 : UInt64(max(deadline, 1))
  switch unsafe td_ath_addr_wait(word, current, until) {
  case UInt64(ATH_OK.rawValue): return 0
  case UInt64(ATH_WOULD_BLOCK.rawValue): return TD_BAD_STATE
  case UInt64(ATH_TIMED_OUT.rawValue): return TD_TIMED_OUT
  default: return TD_BAD_ADDRESS
  }
}

/// Wakes up to `count` threads waiting on `word`.
@c public func td_futex_wake(_ word: UnsafeMutablePointer<UInt32>, _ count: UInt32) -> Int32 {
  _ = unsafe td_ath_addr_wake(word, UInt64(count))
  return 0
}

/// Sleeps until `deadline`: a wait on a word nothing wakes.
@c public func td_sleep(_ deadline: Int64) {
  let word = Atomic<UInt32>(0)
  unsafe withUnsafePointer(to: word) { p in
    let at = unsafe UnsafeMutablePointer<UInt32>(mutating: UnsafeRawPointer(p).assumingMemoryBound(to: UInt32.self))
    // Woken by a stale wake (a word's address outlives the word): the clock says.
    while unsafe td_futex_wait(at, 0, deadline) == 0, Runtime.monotonic() < deadline {}
  }
}

/// The CPUs the kernel runs.
@c public func td_cpu_count() -> Int { Runtime.cpuCount() }
/// What every CPU offers user code beyond the arch's baseline (D128): the
/// kernel doesn't say, so the baseline, tier 1.
@c public func td_cpu_tier() -> UInt32 { 1 }
@c public func td_cpu_features() -> UInt64 { 0 }
@c public func td_cpu_vector_bytes() -> UInt32 { 0 }
/// The RAM the kernel manages, in bytes.
@c public func td_memory_bytes() -> UInt64 { Runtime.memoryBytes() }
/// Whether timings mean something: the kernel doesn't say, so 0.
@c public func td_timing_real() -> UInt32 { 0 }
