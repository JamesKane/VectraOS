// SPDX-License-Identifier: BSD-3-Clause

// pthreads' platform natively (M6c): the floor's, runtime-free, so that
// pthreads serve tier 1's full Swift as well as tier 0 (the hosted build's
// is Sys's, platform/hosted).

import Floor
import TDNative

enum Platform {
  /// A thread's handle (0: none).
  typealias ThreadHandle = UInt64
  static let forever = Int64.max  // no deadline
  static func monotonic() -> Int64 { Runtime.monotonic() }
  static func realtime() -> Int64 { td_utc_now() }

  /// Sleeps while *p == current, until a wake or `deadline`; false if the
  /// deadline passed.
  static func futexWait(_ p: UnsafeMutablePointer<UInt32>, _ current: UInt32, _ deadline: Int64) -> Bool {
    unsafe td_futex_wait(p, current, deadline) != TD_TIMED_OUT
  }
  static func futexWake(_ p: UnsafeMutablePointer<UInt32>, _ count: Int) {
    _ = unsafe td_futex_wake(p, UInt32(truncatingIfNeeded: count))
  }

  /// The calling thread's word (the thread block's slot at 16).
  static var slot: UInt {
    get { unsafe UInt(ThreadBlock.current.load(fromByteOffset: 16, as: UInt64.self)) }
    set { unsafe ThreadBlock.current.storeBytes(of: UInt64(newValue), toByteOffset: 16, as: UInt64.self) }
  }

  static func allocate(_ n: Int) -> UnsafeMutableRawPointer? { unsafe malloc(n) }
  static func release(_ p: UnsafeMutableRawPointer) { unsafe free(p) }

  /// entry(arg) on a new thread: its handle and stack, or nil.
  static func start(_ entry: @convention(c) (UInt) -> Void, _ arg: UInt, stackSize: Int) -> (handle: ThreadHandle, stack: UInt)? {
    FloorThreads.start(entry, arg, stackSize: stackSize).map { ($0.thread, $0.stack) }
  }
  /// Waits for the thread to end, then frees its stack and handle.
  static func join(_ handle: ThreadHandle, _ stack: UInt, stackSize: Int) {
    FloorThreads.waitEnded(stack, stackSize: stackSize)
    FloorThreads.unmapStack(stack, stackSize: stackSize)
    FloorThreads.close(handle)
  }
  /// Keeps a thread (nil: the calling one) to the CPUs of `mask`: 0 or
  /// the errno (ENOSYS: the floor's sched_setaffinity's).
  static func setCPUs(_ handle: ThreadHandle?, _ mask: UInt64) -> Int32 {
    td_thread_set_cpus(handle ?? 0, mask)
  }
  /// Gives up the handle of a thread that will free its own stack.
  static func detach(_ handle: ThreadHandle) { FloorThreads.close(handle) }
  /// Ends the calling thread, freeing `stack` (0: someone else will) as it goes.
  static func exit(unmapping stack: UInt, stackSize: Int) -> Never {
    FloorThreads.exit(unmapping: stack == 0 ? nil : stack, stackSize: stackSize)
  }
  /// A started thread's entry returned: a detached one frees its stack.
  static func finished(unmapping stack: UInt, stackSize: Int) {
    if stack != 0 { FloorThreads.exit(unmapping: stack, stackSize: stackSize) }
  }
}
