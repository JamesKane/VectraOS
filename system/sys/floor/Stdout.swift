// SPDX-License-Identifier: BSD-3-Clause

// stdout: Embedded Swift's print writes through putchar, a line at a time
// (at most 216 bytes; a longer line is split), each line one log_write to
// the console, so that lines of several processes don't mix. In a process
// without the LOG authority the kernel refuses them and they go nowhere.
//
// stderr is stdout, flushed; stdin is empty.

import Synchronization
import TDNative

enum Stdout {
  static let recordMax = 216

  /// A line, and room for its newline.
  nonisolated(unsafe) static var line = InlineArray<217, UInt8>(repeating: 0)
  nonisolated(unsafe) static var count = 0
  /// The severity of the line being written (D209): `writeLine` sets it
  /// under the lock, and it is INFO otherwise, as every print's.
  nonisolated(unsafe) static var severity = TD_LOG_INFO
  static let lock = RuntimeLock()

  static func put(_ byte: UInt8) {
    if byte == UInt8(ascii: "\n") {
      flushLocked(line: true)
      return
    }
    line[count] = byte
    count += 1
    if count == recordMax { flushLocked() }
  }

  static func write(_ text: StaticString) {
    lock.locked {
      unsafe text.withUTF8Buffer { buffer in for unsafe b in unsafe buffer { put(b) } }
    }
  }

  static func flush() { lock.locked { flushLocked() } }

  /// A line at `severity` (Log's): what's buffered is written out first,
  /// then the line, with its mark (a longer one is split, as print's is, each
  /// part marked).
  @unsafe static func writeLine(_ severity: UInt8, _ text: UnsafePointer<UInt8>?, _ n: Int) {
    lock.locked {
      flushLocked()
      self.severity = severity
      if let text { for i in 0..<n { put(unsafe text[i]) } }
      flushLocked(line: true)
      self.severity = TD_LOG_INFO
    }
  }

  /// Writes out what's buffered; `ended`: a line ends there.
  static func flushLocked(line ended: Bool = false) {
    if ended {
      line[count] = UInt8(ascii: "\n")
      count += 1
    }
    defer { count = 0 }
    guard count > 0, severity >= LogLevel.level else { return }
    // The mark and the text in one call, so that nothing comes between them.
    var marked = InlineArray<220, UInt8>(repeating: 0)
    var n = 0
    if severity >= TD_LOG_WARNING {
      marked[0] = severity >= TD_LOG_ERROR ? UInt8(ascii: "E") : UInt8(ascii: "W")
      marked[1] = UInt8(ascii: ">")
      marked[2] = UInt8(ascii: " ")
      n = 3
    }
    for i in 0..<count {
      marked[n] = line[i]
      n += 1
    }
    _ = unsafe withUnsafePointer(to: &marked) { p in unsafe td_ath_log_write(p, UInt64(n)) }
  }
}

/// stdout's bytes from C (the libc's stdio, system/libc/native/stdio.c):
/// written as lines, as putchar's are.
@c public func td_stdout_write(_ bytes: UnsafeRawPointer, _ n: Int) {
  Stdout.lock.locked {
    for i in 0..<n { Stdout.put(unsafe bytes.load(fromByteOffset: i, as: UInt8.self)) }
  }
}

@c public func td_stdout_flush() { Stdout.flush() }

/// stderr's bytes: stdout's, flushed.
@c public func td_stderr_write(_ bytes: UnsafeRawPointer, _ n: Int) {
  unsafe td_stdout_write(bytes, n)
  Stdout.flush()
}

/// stdin's bytes: none, its end; stdout flushed first.
@c public func td_stdin_read(_ buffer: UnsafeMutableRawPointer, _ n: Int) -> Int {
  Stdout.flush()
  return 0
}

@c public func putchar(_ c: Int32) -> Int32 {
  Stdout.lock.locked { Stdout.put(UInt8(truncatingIfNeeded: c)) }
  return c
}

/// The runtime's lock: Sys.Lock's design (system/sys/api/Lock.swift) over
/// addr_wait, for what sits below Sys (the heap, stdout, the start
/// table). One mechanism with C's: it is td_native.h's `td_lock_t`, which
/// runtime.c takes too. Not a class: the heap's lock can't come
/// from the heap.
struct RuntimeLock: ~Copyable, Sendable {
  let word = Atomic<UInt32>(0)

  borrowing func locked<R>(_ body: () -> R) -> R {
    let lock = unsafe UnsafeMutablePointer<td_lock_t>(bitPattern: UInt(address))!
    unsafe td_lock_acquire(lock)
    defer { unsafe td_lock_release(lock) }
    return body()
  }

  var address: UInt64 { unsafe withUnsafePointer(to: word) { UInt64(UInt(bitPattern: $0)) } }
}
