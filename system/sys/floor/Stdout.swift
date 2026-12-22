// SPDX-License-Identifier: BSD-3-Clause

// stdout: Embedded Swift's print writes through putchar, a line at a time
// (at most 216 bytes; a longer line is split). A process its parent gave
// an fd 1 (D46, td_stdio.h) writes its lines into that ring (stdio.c); any
// other writes each line as one log_write to the console, so that lines of
// several processes don't mix. In a process without the LOG authority the
// kernel refuses them and they go nowhere. A line with a severity is the
// log's, and goes to the console either way.
//
// stderr is its own ring when the parent gave fd 2, stdout's (flushed)
// otherwise. stdin is fd 0's ring, or empty without one.
//
// A ring whose reader has gone raises a note (runtime.c's td_note), and
// that only once the lock is let go: the note's handler may print.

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
  /// The line being written is the log's (`writeLine`), whatever fd 1 is.
  nonisolated(unsafe) static var logs = false
  static let lock = RuntimeLock()

  /// False if a line went nowhere, its reader gone.
  static func put(_ byte: UInt8) -> Bool {
    if byte == UInt8(ascii: "\n") { return flushLocked(line: true) }
    line[count] = byte
    count += 1
    return count < recordMax || flushLocked()
  }

  /// What `written` says, once the lock is let go: false raises the note.
  static func raising(_ written: Bool) -> Bool {
    if !written { td_closed_pipe() }
    return written
  }

  @unsafe static func write(_ bytes: UnsafeRawPointer, _ n: Int) -> Bool {
    raising(lock.locked {
      for i in 0..<n { if !put(unsafe bytes.load(fromByteOffset: i, as: UInt8.self)) { return false } }
      return true
    })
  }

  static func write(_ text: StaticString) { _ = unsafe write(text.utf8Start, text.utf8CodeUnitCount) }

  static func flush() -> Bool { raising(lock.locked { flushLocked() }) }

  /// A line at `severity` (Log's): what's buffered is written out first,
  /// then the line, with its mark (a longer one is split, as print's is, each
  /// part marked).
  @unsafe static func writeLine(_ severity: UInt8, _ text: UnsafePointer<UInt8>?, _ n: Int) {
    _ = raising(lock.locked {
      let written = flushLocked()
      self.severity = severity
      logs = true
      if let text { for i in 0..<n { _ = put(unsafe text[i]) } }
      _ = flushLocked(line: true)
      logs = false
      self.severity = TD_LOG_INFO
      return written
    })
  }

  /// Writes out what's buffered; `ended`: a line ends there. False if it
  /// went nowhere, its reader gone.
  static func flushLocked(line ended: Bool = false) -> Bool {
    if ended {
      line[count] = UInt8(ascii: "\n")
      count += 1
    }
    defer { count = 0 }
    guard count > 0 else { return true }
    if !logs {
      let put = unsafe withUnsafePointer(to: &line) { p in unsafe td_stdio_put_fd(1, p, UInt64(count)) }
      if put != TD_STDIO_NONE { return put == TD_STDIO_OK }
    }
    guard severity >= LogLevel.level else { return true }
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
    return true
  }
}

/// stdout's bytes from C (the libc's stdio, system/libc/native/stdio.c):
/// written as lines, as putchar's are.
@c public func td_stdout_write(_ bytes: UnsafeRawPointer, _ n: Int) -> Bool { unsafe Stdout.write(bytes, n) }

@c public func td_stdout_flush() -> Bool { Stdout.flush() }

/// stderr's bytes: fd 2's ring if the process has one (stdout flushed
/// first, to keep their order), else stdout's, flushed.
@c public func td_stderr_write(_ bytes: UnsafeRawPointer, _ n: Int) -> Bool {
  if unsafe td_stdio_has(2, nil) {
    _ = Stdout.flush()
    return unsafe td_stdio_write_fd(2, bytes, UInt64(n))
  }
  return unsafe Stdout.write(bytes, n) && Stdout.flush()
}

/// stdin's bytes: its ring's (0 at its end), or none without one; stdout
/// flushed first.
@c public func td_stdin_read(_ buffer: UnsafeMutableRawPointer, _ n: Int) -> Int {
  _ = Stdout.flush()
  return max(0, Int(unsafe td_stdio_read(buffer, UInt64(n))))
}

@c public func putchar(_ c: Int32) -> Int32 {
  let byte = UInt8(truncatingIfNeeded: c)
  return Stdout.raising(Stdout.lock.locked { Stdout.put(byte) }) ? Int32(byte) : -1
}

/// The runtime's lock: Sys.Lock's design (system/sys/api/Lock.swift) over
/// addr_wait, for what sits below Sys (the heap, stdout, the start
/// table). One mechanism with C's: it is td_native.h's `td_lock_t`, which
/// stdio.c and runtime.c take too. Not a class: the heap's lock can't come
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
