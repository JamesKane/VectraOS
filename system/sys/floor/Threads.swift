// SPDX-License-Identifier: BSD-3-Clause

// Threads the floor starts (M6c): for pthreads beneath tier 1's full Swift
// as well as tier 0, so runtime-free, and for Sys's own threads, which
// take Swift closures and start through td_thread_start. Each gets a stack
// of its own mapped from a Memory, its block and TLS at the stack's top
// (ThreadBlock.prepare), which thread_create is given as its thread
// pointer, and runs a C function with an argument from
// td_floor_thread_entry, on the process's SchedContext.
//
// Whoever waits for its end unmaps the stack (pthreads). The kernel has no
// wait for a thread's end, so the thread says it: a word in its block goes
// to 1 as its last use of the stack (td_thread_leave), and the waiter
// sleeps on that. A thread nobody will wait for unmaps its own stack
// there, as Sys's threads always do.
//
// The process ends when its last thread does, as POSIX says: a Domain
// outlives its threads, so the floor counts them.

import Synchronization
import TDNative

public enum FloorThreads {
  public static let stackSize = 256 * 1024
  static let minimumStackSize = 16 * 1024
  /// The page below every stack, which can be read and not written: a
  /// stack that overflows faults on it (vm_protect takes no access of none).
  static let guardSize = 4096

  /// The threads of the process, its first among them.
  static let live = Atomic<Int>(1)

  public typealias Entry = @convention(c) (UInt) -> Void

  /// The bytes mapped for a stack of `size` usable bytes (0: the default's,
  /// whose block and TLS come out of it): whole pages, the thread's block
  /// and TLS above a stack of an asked size, and the guard page below.
  public static func mappingLength(stackSize size: Int) -> Int {
    let wanted = size == 0 ? stackSize : max(size, minimumStackSize) + ThreadBlock.areaSize
    return ((wanted + 4095) & ~4095) + guardSize
  }

  /// entry(arg) on a new thread of this process: its handle (the caller's)
  /// and its stack's address, which the caller unmaps once it has ended
  /// (with the same `stackSize`); or nil.
  public static func start(_ entry: Entry, _ arg: UInt, stackSize size: Int = 0) -> (thread: UInt64, stack: UInt)? {
    let (thread, stack, status) = launch(entry, arg, ownsStack: false, stackSize: size)
    return status == 0 ? (thread, stack) : nil
  }

  /// entry(arg) on a new thread with a new stack: its handle, the stack's
  /// address and ATH_OK, or zeros and why not. With `ownsStack`, the thread
  /// unmaps the stack as it exits.
  static func launch(_ entry: Entry, _ arg: UInt, ownsStack: Bool, stackSize size: Int = 0)
    -> (thread: UInt64, stack: UInt, status: UInt64)
  {
    let length = mappingLength(stackSize: size)
    let noMemory = UInt64(ATH_NO_MEMORY.rawValue)
    let stack = Heap.map(length)
    guard stack != 0 else { return (0, 0, noMemory) }
    guard td_ath_vm_protect(td_runtime_domain, UInt64(stack), UInt64(guardSize), TD_PROT_READ) == 0,
          let record = unsafe malloc(24) else {
      Heap.unmap(stack, length)
      return (0, 0, noMemory)
    }
    // Its block and TLS at the stack's top, and the stack below them (amd64
    // code expects to have been called: 8 off 16 at entry).
    let area = area(ofStack: stack, length)
    _ = unsafe ThreadBlock.prepare(area)
    #if arch(x86_64)
      let top = UInt64(area & ~15) - 8
    #else
      let top = UInt64(area & ~15)
    #endif
    unsafe record.storeBytes(of: unsafe unsafeBitCast(entry, to: UInt.self), toByteOffset: 0, as: UInt.self)
    unsafe record.storeBytes(of: arg, toByteOffset: 8, as: UInt.self)
    unsafe record.storeBytes(of: ownsStack ? stack : 0, toByteOffset: 16, as: UInt.self)
    let pc: @convention(c) (UInt64) -> Void = td_floor_thread_entry
    let entryAddress = unsafe UInt64(UInt(bitPattern: unsafeBitCast(pc, to: UnsafeRawPointer.self)))
    let made = td_ath_thread_create(td_runtime_domain, td_runtime_sched, entryAddress, top,
                                    UInt64(UInt(bitPattern: record)), UInt64(ThreadBlock.pointer(in: area)))
    var status = made.status
    if status == 0 {
      live.wrappingAdd(1, ordering: .relaxed)
      status = td_ath_thread_start(made.r1)
      if status == 0 { return (made.r1, stack, 0) }
      live.wrappingSubtract(1, ordering: .relaxed)
      _ = td_ath_close(made.r1)
    }
    unsafe free(record)
    Heap.unmap(stack, length)
    return (0, 0, status)
  }

  /// Where the block and TLS of the thread whose stack is the `length`
  /// bytes at `stack` go.
  static func area(ofStack stack: UInt, _ length: Int) -> UInt { stack + UInt(length - ThreadBlock.areaSize) }

  /// The word of a thread's block that is 1 once the thread has ended.
  static func ended(_ block: UInt) -> UnsafeMutablePointer<UInt32> { unsafe UnsafeMutablePointer(bitPattern: block + 48)! }

  /// Waits until the thread `start` gave this stack to has ended (`size`:
  /// what it was started with).
  public static func waitEnded(_ stack: UInt, stackSize size: Int = 0) {
    let area = area(ofStack: stack, mappingLength(stackSize: size))
    let word = unsafe ended(ThreadBlock.blockAddress(ThreadBlock.pointer(in: area)))
    // A wait that found the word changed has seen the store; the read after it orders what the thread wrote.
    while unsafe UnsafePointer<Atomic<UInt32>>(OpaquePointer(word)).pointee.load(ordering: .acquiring) == 0 {
      _ = unsafe td_ath_addr_wait(word, 0, 0)
    }
  }

  public static func close(_ handle: UInt64) { _ = td_ath_close(handle) }

  /// A stack whose thread has ended, unmapped (`size`: what it was started with).
  public static func unmapStack(_ stack: UInt, stackSize size: Int = 0) { Heap.unmap(stack, mappingLength(stackSize: size)) }

  /// The stack the calling floor thread unmaps as it exits, in its block's
  /// slot at 40 (0: its joiner does, or the floor didn't start it).
  static var ownStack: UInt {
    get { unsafe UInt(ThreadBlock.current.load(fromByteOffset: 40, as: UInt64.self)) }
    set { unsafe ThreadBlock.current.storeBytes(of: UInt64(newValue), toByteOffset: 40, as: UInt64.self) }
  }

  /// Ends the calling thread, unmapping `stack` as it goes (by default the
  /// one it owns, if any). A given stack was started with `size` (0: the
  /// default). The last thread ends the process, with 0.
  public static func exit(unmapping given: UInt? = nil, stackSize size: Int = 0) -> Never {
    if live.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 { Floor.exit(0) }
    let stack = given ?? ownStack
    // (The stack a thread owns is td_thread_start's, of the default size.)
    let length = mappingLength(stackSize: given == nil ? 0 : size)
    if stack != 0 { unsafe td_thread_leave(td_runtime_domain, UInt64(stack), UInt64(length), nil) }
    unsafe td_thread_leave(td_runtime_domain, 0, 0, ended(UInt(bitPattern: ThreadBlock.current)))
  }
}

/// Where a floor thread begins: on its own stack, with its start record.
@c func td_floor_thread_entry(_ arg: UInt64) {
  let record = unsafe UnsafeMutableRawPointer(bitPattern: UInt(arg))!
  let entry = unsafe unsafeBitCast(record.load(fromByteOffset: 0, as: UInt.self), to: FloorThreads.Entry.self)
  let value = unsafe record.load(fromByteOffset: 8, as: UInt.self)
  let stack = unsafe record.load(fromByteOffset: 16, as: UInt.self)
  unsafe free(record)
  FloorThreads.ownStack = stack
  entry(value)
  FloorThreads.exit()
}

/// Starts entry(arg) on a thread with a stack of its own, which it unmaps
/// as it exits: 0 and its handle (the caller's) in `*thread`, or the
/// status (abi.h's: ATH_NO_MEMORY, or thread_create's).
@c public func td_thread_start(_ thread: UnsafeMutablePointer<UInt64>, _ entry: FloorThreads.Entry, _ arg: UInt) -> Int32 {
  let (handle, _, status) = FloorThreads.launch(entry, arg, ownsStack: true)
  if status == 0 { unsafe thread.pointee = handle }
  return Int32(truncatingIfNeeded: status)
}

/// Ends the calling thread, unmapping the stack it owns (FloorThreads.exit).
@c public func td_thread_exit() -> Never { FloorThreads.exit() }
