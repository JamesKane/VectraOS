// SPDX-License-Identifier: BSD-3-Clause

// Log lines with a severity (D209), at the floor: a process's level, and a
// line written as one debuglog record whose severity the console shows (`W>`
// and `E>` for WARNING and above). The level is LOG's, which the launcher
// sets from the kernel command line's `croi.log=` by the program's name; it
// is read once, at start, and INFO without one. A line below it takes no
// ring slot, and neither does a `print` (INFO) when the level is above INFO
// (Stdout.flushLocked).
//
// The floor has no String (it is compiled with -no-allocations): a line is
// bytes here, and Sys's `Log` (system/sys/api/Log.swift) makes them from an
// autoclosure. The functions are C's, so tier 1's programs, built with the
// full Swift, reach them too.
//
// A process that has a stdout ring (D46) has no severity per line: a ring
// carries bytes, so its Log lines are written there as `print`'s.

import CroiSyscall

enum LogLevel {
  /// The lowest severity this process writes; lower ones take no record.
  nonisolated(unsafe) static var level = UInt8(CROI_LOG_INFO)

  static func enabled(_ severity: UInt8) -> Bool { severity >= level }

  /// The level a name spells: trace, debug, info, warning or error; nil
  /// for any other. `name` is `count` bytes.
  static func parse(_ name: UnsafePointer<UInt8>, _ count: Int) -> UInt8? {
    func same(_ word: StaticString) -> Bool {
      guard word.utf8CodeUnitCount == count else { return false }
      for i in 0..<count where unsafe name[i] != word.utf8Start[i] { return false }
      return true
    }
    if same("trace") { return UInt8(CROI_LOG_TRACE) }
    if same("debug") { return UInt8(CROI_LOG_DEBUG) }
    if same("info") { return UInt8(CROI_LOG_INFO) }
    if same("warning") { return UInt8(CROI_LOG_WARNING) }
    if same("error") { return UInt8(CROI_LOG_ERROR) }
    return nil
  }

  /// Sets the level from `LOG=` in the environment, if it names one.
  static func read(environment envp: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
    var i = 0
    while let entry = unsafe envp[i] {
      i += 1
      let bytes = unsafe UnsafeRawPointer(entry).assumingMemoryBound(to: UInt8.self)
      guard unsafe bytes[0] == UInt8(ascii: "L"), bytes[1] == UInt8(ascii: "O"), bytes[2] == UInt8(ascii: "G"),
            bytes[3] == UInt8(ascii: "=") else { continue }
      var count = 0
      while unsafe bytes[4 + count] != 0 { count += 1 }
      if let named = unsafe parse(bytes + 4, count) { level = named }
      return
    }
  }
}

/// The process's level, as a severity (log.h's CROI_LOG_*).
@c public func td_log_level() -> UInt8 { LogLevel.level }

@c public func td_log_set_level(_ severity: UInt8) { LogLevel.level = severity }

/// Whether a line of `severity` is written.
@c public func td_log_enabled(_ severity: UInt8) -> Bool { LogLevel.enabled(severity) }

/// A line of `n` bytes at `severity`, if it is enabled.
@c public func td_log_write(_ severity: UInt8, _ text: UnsafeRawPointer, _ n: Int) {
  guard LogLevel.enabled(severity) else { return }
  unsafe Stdout.writeLine(severity, text.assumingMemoryBound(to: UInt8.self), n)
}
