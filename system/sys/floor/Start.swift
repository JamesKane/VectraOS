// SPDX-License-Identifier: BSD-3-Clause

// The floor's start (M6c): what every native process runs before and after
// its `main`, tier 0's Embedded Swift and tier 1's full Swift alike.
// _start (entry/<arch>.S) calls td_start with the address of the startup
// block its parent mapped (system/sys/api/Startup.swift has the layout): a
// handle table, then the argument, environment and name strings.
//
// The floor never touches Swift's runtime (no arrays, strings, classes or
// lazy globals: it is compiled with -no-allocations), so that it can run
// beneath the full runtime as well as Embedded Swift: the block, which is
// mapped read only, is copied to the heap whole, `argv` and `environ` point
// at its NUL-terminated strings, and the handles stay in a raw table until
// taken, through td_floor.h's functions.
//
// Calls are td_ath.h's, over the kernel's abi.h; the floor is VectraOS's
// one user runtime (D49).

import LibC
import TDNative

/// What the floor knows of the machine and the process, for the libc and
/// td_floor.h: the support page's words and the process's own handles (C
/// globals, runtime.c, so that a shared object sees the program's, M5k).
public enum Runtime {
  /// Nanoseconds on the monotonic clock: the CPU's counter at the rate the
  /// support page gives, with no call, in two parts as the kernel does it
  /// for its deadlines (a count times 10^9 doesn't fit 64 bits).
  public static func monotonic() -> Int64 {
    let hz = td_support(ATH_SUPPORT_COUNTER_HZ)
    guard hz != 0 else { return 0 }
    let ticks = td_counter()
    return Int64(bitPattern: ticks / hz &* 1_000_000_000 &+ ticks % hz &* 1_000_000_000 / hz)
  }

  /// The CPUs the kernel runs.
  public static func cpuCount() -> Int { max(1, Int(td_support(ATH_SUPPORT_CORES))) }

  /// The RAM the kernel manages, in bytes.
  public static func memoryBytes() -> UInt64 { td_support(ATH_SUPPORT_FRAMES_TOTAL) &* 4096 }
}

/// What the process was started with, as the floor keeps it: the startup
/// block on the heap, the handles in a table (a slot 0 once taken), and C's
/// argv and environ.
public enum ProcessStart {
  nonisolated(unsafe) public internal(set) static var handleCount = 0
  nonisolated(unsafe) static var infos: UnsafeMutablePointer<UInt32>? = nil
  nonisolated(unsafe) static var handles: UnsafeMutablePointer<UInt64>? = nil
  nonisolated(unsafe) public internal(set) static var argc: Int32 = 0
  nonisolated(unsafe) public internal(set) static var argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
  /// The names table: each namespace handle's path, by its argument.
  nonisolated(unsafe) public internal(set) static var nameCount: Int32 = 0
  nonisolated(unsafe) public internal(set) static var names: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? = nil
  /// The directory's place in the names table, from 1; 0 for `/`.
  nonisolated(unsafe) static var directory: Int32 = 0
  /// Guards the table of handles: two threads taking one handle each get one or
  /// none, never the same twice.
  static let lock = RuntimeLock()

  /// The handle started with `info`, the caller's from then on; nil if
  /// there was none or it was taken.
  public static func take(_ info: UInt32) -> UInt64? {
    lock.locked { () -> UInt64? in
      guard let infos = unsafe infos, let handles = unsafe handles else { return nil }
      for i in 0..<handleCount where unsafe infos[i] == info && handles[i] != 0 {
        let h = unsafe handles[i]
        unsafe handles[i] = 0
        return h
      }
      return nil
    }
  }

  /// The handle started with `info`, left where it is; nil if there was
  /// none or it was taken.
  public static func peek(_ info: UInt32) -> UInt64? {
    lock.locked { () -> UInt64? in
      guard let infos = unsafe infos, let handles = unsafe handles else { return nil }
      for i in 0..<handleCount where unsafe infos[i] == info && handles[i] != 0 { return unsafe handles[i] }
      return nil
    }
  }

  /// The info word of handle `i` if it hasn't been taken, else nil.
  public static func remaining(_ i: Int) -> UInt32? {
    lock.locked { () -> UInt32? in
      guard i >= 0, i < handleCount, let infos = unsafe infos, let handles = unsafe handles, unsafe handles[i] != 0
      else { return nil }
      return unsafe infos[i]
    }
  }

  /// The environment, as C's environ (runtime.c's).
  public static var environ: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? { unsafe TDNative.environ }
}

/// Ends the process with `code`: the handlers atexit and __cxa_atexit
/// registered, last first, then stdout written out, and each descriptor's
/// end. A stdout whose reader has gone raises its note here too, so the
/// process may end by that instead.
public func exit(_ code: Int64) -> Never { unsafe finish(code, saying: nil, 0) }

/// exit, with `length` bytes of `message` said last, to the status page.
@unsafe func finish(_ code: Int64, saying message: UnsafePointer<CChar>?, _ length: Int) -> Never {
  td_run_exit_handlers()
  _ = Stdout.flush()
  td_stdio_end()
  if let message = unsafe message { unsafe say(message, length) }
  td_ath_domain_exit(td_runtime_domain, UInt64(bitPattern: code))
}

/// `length` bytes of `message` and a NUL to the status page the parent
/// gave, if it did (TD_START_STATUS).
@unsafe func say(_ message: UnsafePointer<CChar>, _ length: Int) {
  guard let page = ProcessStart.take(TD_START_STATUS) else { return }
  let mapped = td_ath_vm_map(td_runtime_domain, page, 0, 4096, 0, TD_PROT_READ | TD_PROT_WRITE)
  if mapped.status == 0, let to = unsafe UnsafeMutablePointer<CChar>(bitPattern: UInt(mapped.r1)) {
    for i in 0..<length { unsafe to[i] = message[i] }
    unsafe to[length] = 0
  }
  _ = td_ath_close(page)
}

/// A process ended by a note it raised on itself (runtime.c's td_note): the
/// note is its exit string, and nothing else is done.
@c public func td_note_end(_ text: UnsafePointer<CChar>) -> Never {
  var length = 0
  while length < 127, unsafe text[length] != 0 { length += 1 }
  unsafe say(text, length)
  td_ath_domain_exit(td_runtime_domain, 1)
}

/// The startup block's words, bounds checked against its own length.
struct StartupBlock {
  let base: UnsafePointer<UInt8>
  let size: Int

  /// The block at `address`, if it is one this floor knows.
  init?(at address: UInt64) {
    guard address & 7 == 0, let p = unsafe UnsafePointer<UInt8>(bitPattern: UInt(address)) else { return nil }
    let words = unsafe UnsafeRawPointer(p)
    guard unsafe words.load(as: UInt32.self) == 0x5348_5441, unsafe words.load(fromByteOffset: 4, as: UInt32.self) == 1
    else { return nil }  // "ATHS", version 1
    unsafe base = p
    size = unsafe Int(words.load(fromByteOffset: 8, as: UInt32.self))
    guard size >= 48, UInt64(handleTable) + 16 * UInt64(handleCount) <= UInt64(size) else { return nil }
  }

  /// The 32-bit word at `at`; 0 past the end.
  func word(_ at: Int) -> UInt32 {
    guard at >= 0, at + 4 <= size else { return 0 }
    return unsafe UnsafeRawPointer(base).loadUnaligned(fromByteOffset: at, as: UInt32.self)
  }
  var handleCount: Int { Int(word(12)) }
  var handleTable: Int { Int(word(16)) }
  func info(_ i: Int) -> UInt32 { word(handleTable + 16 * i) }
  func value(_ i: Int) -> UInt64 {
    let at = handleTable + 16 * i + 8
    return UInt64(word(at)) | UInt64(word(at + 4)) << 32
  }
  /// The first entry's value with `info`, or 0.
  func find(_ info: UInt32) -> UInt64 {
    for i in 0..<handleCount where self.info(i) == info { return value(i) }
    return 0
  }
}

/// The strings of the list whose count and offset are the block's words at
/// `countAt` and `offsetAt`, in the block's copy at `kept`: a null-ended
/// table of pointers, and how many.
func strings(_ block: StartupBlock, _ kept: UnsafeMutablePointer<UInt8>, _ countAt: Int, _ offsetAt: Int)
  -> (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, Int32)
{
  let size = block.size
  // A string takes a byte at least, so no more of them than the block has bytes.
  let number = min(Int(block.word(countAt)), size)
  let table = unsafe needed(8 * (number + 1)).assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self)
  var n = 0
  var at = Int(block.word(offsetAt))
  while n < number && at < size {
    let start = at
    while unsafe at < size && kept[at] != 0 { at += 1 }
    if at == size { break }  // unterminated: not a string
    unsafe table[n] = unsafe UnsafeMutableRawPointer(kept + start).assumingMemoryBound(to: CChar.self)
    at += 1
    n += 1
  }
  unsafe table[n] = nil
  return unsafe (table, Int32(n))
}

/// Memory the start can't go on without.
func needed(_ size: Int) -> UnsafeMutableRawPointer {
  if let p = unsafe malloc(size) { return unsafe p }
  Stdout.write("floor: no memory to start in\n")
  td_ath_domain_exit(td_runtime_domain, 126)
}

@c public func td_start(_ address: UInt64) -> Never {
  // Without a block there is no Domain to end by, and no console to say so
  // on: a trap, which the parent sees as a fault.
  guard let block = unsafe StartupBlock(at: address) else { td_trap() }
  td_runtime_domain = block.find(TD_START_DOMAIN)
  td_runtime_sched = block.find(TD_START_SCHED)
  guard td_runtime_domain != 0 else { td_trap() }
  td_runtime_startup = address
  // The record of a linked program's objects (linkmap(6)), if it's one this
  // floor knows; any other is refused, its libraries unusable.
  let link = block.find(TD_START_LINK_MAP)
  if link != 0 {
    let map = unsafe UnsafeRawPointer(bitPattern: UInt(link))!.load(as: croi_link_map_t.self)
    guard map.magic == UInt64(CROI_LINK_MAP_MAGIC), map.version == UInt64(CROI_LINK_MAP_VERSION) else {
      Stdout.write("floor: the program's record of its libraries is a version this floor doesn't know\n")
      _ = Stdout.flush()
      td_ath_domain_exit(td_runtime_domain, 127)
    }
    td_runtime_link_map = link
  }
  // The thread pointer is there from the first instruction (the starter's
  // thread_create gave it); what it points at is laid out here.
  guard unsafe td_thread_block() != 0 else {
    Stdout.write("floor: started with no thread pointer: this program needs the loader for PIEs\n")
    td_ath_domain_exit(td_runtime_domain, 126)
  }
  ThreadBlock.layOutMain()

  // The block and the handle table onto the heap, for the program's life.
  let size = block.size, count = block.handleCount
  let kept = unsafe needed(size).assumingMemoryBound(to: UInt8.self)
  unsafe kept.update(from: block.base, count: size)
  let infos = unsafe needed(max(4 * count, 4)).assumingMemoryBound(to: UInt32.self)
  let table = unsafe needed(max(8 * count, 8)).assumingMemoryBound(to: UInt64.self)
  for i in 0..<count {
    let info = block.info(i)
    unsafe infos[i] = info
    // The process's own Domain and SchedContext stay the floor's, as does the record.
    unsafe table[i] = info == TD_START_DOMAIN || info == TD_START_SCHED || info == TD_START_LINK_MAP ? 0 : block.value(i)
  }
  unsafe ProcessStart.infos = infos
  unsafe ProcessStart.handles = table
  ProcessStart.handleCount = count
  let (argv, argc) = unsafe strings(block, kept, 20, 24)
  let (envp, _) = unsafe strings(block, kept, 28, 32)
  let (names, nameCount) = unsafe strings(block, kept, 36, 40)
  unsafe ProcessStart.argv = argv
  ProcessStart.argc = argc
  unsafe environ = envp
  unsafe ProcessStart.names = names
  ProcessStart.nameCount = nameCount
  ProcessStart.directory = Int32(truncatingIfNeeded: block.word(44))
  unsafe LogLevel.read(environment: envp)
  // Its descriptors, if the parent gave it any (D46): stdout and stdin on rings.
  td_stdio_start()

  // The program's initializers (a full Swift runtime registers its metadata
  // from them), then its main.
  td_run_initializers()
  let code = unsafe main(ProcessStart.argc, ProcessStart.argv)
  exit(Int64(code))
}

@c public func __stack_chk_fail() -> Never {
  Stdout.write("stack smashed: process ends\n")
  exit(-1)
}

/// getenv over environ: runtime.c's weak getenv.
@c(td_boot_getenv) public func bootGetenv(_ name: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>? {
  guard let env = unsafe environ else { return nil }
  return unsafe LibC.getenv(name, in: UnsafePointer(env))
}

/// The program's argv and argc, for a runtime that asks (Swift's
/// CommandLine, M6e): kept for the process's life.
@c public func td_argv(_ argc: UnsafeMutablePointer<Int32>?) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? {
  if let argc = unsafe argc { unsafe argc.pointee = ProcessStart.argc }
  return unsafe ProcessStart.argv
}

/// exit (C23 §7.24.4.4) under its C name.
@c(exit) public func exportedExit(_ code: Int32) -> Never { exit(Int64(code)) }

// td_floor.h: the above for what can't import this module (tier 1's Sys).
@c public func td_monotonic() -> Int64 { Runtime.monotonic() }

@c public func td_exit(_ code: Int64) -> Never { exit(code) }

// td_floor.h's, its TD_EXITS_MAX 128 (the floor sees td_native.h alone).
@c public func td_exits(_ message: UnsafePointer<CChar>?) -> Never {
  var length = 0
  if let m = unsafe message { while length < 127, unsafe m[length] != 0 { length += 1 } }
  guard length > 0, let m = unsafe message else { exit(0) }
  // A number says itself as a code too.
  var code: Int64 = 0
  for i in 0..<length {
    let c = unsafe m[i]
    guard c >= 0x30, c <= 0x39, code < 256 else {
      code = 256
      break
    }
    code = code * 10 + Int64(c - 0x30)
  }
  // "0" says success, whatever its digits: no page, so the parent reads "" as it
  // would of an exit 0, not a failure with a reason.
  if code == 0 { exit(0) }
  unsafe finish(code < 256 ? code : 1, saying: m, length)
}
@c public func td_startup_take(_ info: UInt32) -> UInt64 { ProcessStart.take(info) ?? 0 }
@c public func td_startup_peek(_ info: UInt32) -> UInt64 { ProcessStart.peek(info) ?? 0 }
@c public func td_startup_count() -> Int { ProcessStart.handleCount }
@c public func td_startup_info(_ i: Int) -> UInt32 { ProcessStart.remaining(i) ?? 0 }
@c public func td_startup_names(_ count: UnsafeMutablePointer<Int32>?) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? {
  if let count = unsafe count { unsafe count.pointee = ProcessStart.nameCount }
  return unsafe ProcessStart.names
}
@c public func td_startup_directory() -> UnsafePointer<CChar> {
  let i = ProcessStart.directory
  if i > 0, i <= ProcessStart.nameCount, let name = unsafe ProcessStart.names?[Int(i) - 1] { return unsafe UnsafePointer(name) }
  let root: StaticString = "/"
  return unsafe UnsafeRawPointer(root.utf8Start).assumingMemoryBound(to: CChar.self)
}
