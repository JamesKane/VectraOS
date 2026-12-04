// SPDX-License-Identifier: BSD-3-Clause

// The shared test report (D209): what a test program says while it runs and
// when it ends. The program's source files compile this one in beside
// `user/test/native/Check.swift` (the wrapper that writes through Sys's
// `Log`); the host's tests (`user/test/report/tests`) drive it with a sink
// of their own.
//
// A passing check is a DEBUG line, a failing one an ERROR line. Detail
// (`keep`) goes to a buffer of the last `capacity` lines and to DEBUG; the
// first failure prints the buffer at ERROR, unless DEBUG was already
// showing it, then its own line; detail kept after that is said at
// ERROR too. `summary` is the one INFO line a program
// ends with. Nothing allocates once the buffer is full: a line replaces
// the oldest.

/// Where a line goes: its severity (log.h's numbers) and its text.
typealias ReportSink = (_ severity: UInt8, _ text: String) -> Void

struct TestReport {
  static let capacity = 128
  static let debug: UInt8 = 0x20
  static let info: UInt8 = 0x30
  static let error: UInt8 = 0x50

  /// Checks made, and those that failed.
  var checks = 0
  var failures = 0
  /// The names of the checks that failed, in order.
  private(set) var failedNames: [String] = []
  /// The last `capacity` detail lines, the oldest at `first` once full.
  private var lines: [String] = []
  private var first = 0
  /// Whether the buffer was printed for a failure.
  private(set) var replayed = false

  init() { lines.reserveCapacity(Self.capacity) }

  /// The lines held, oldest first.
  var held: [String] {
    var out: [String] = []
    out.reserveCapacity(lines.count)
    for i in 0..<lines.count { out.append(lines[(first + i) % lines.count]) }
    return out
  }

  /// Keeps `line` as detail, and says it at DEBUG if that is shown. After a failure it is said at ERROR: what a
  /// program notes past a failure (a status read after it) is what explains it.
  mutating func keep(_ line: String, debugShown: Bool, _ sink: ReportSink) {
    store(line)
    if debugShown { sink(Self.debug, line) } else if replayed { sink(Self.error, line) }
  }

  private mutating func store(_ line: String) {
    if lines.count < Self.capacity {
      lines.append(line)
    } else {
      lines[first] = line
      first = (first + 1) % Self.capacity
    }
  }

  /// One check: `<program>: ok: <what>` kept as detail, `<program>: FAILED: <what>` at ERROR. The first failure
  /// prints the buffer before its line, at ERROR (unless `debugShown`: DEBUG showed it already).
  mutating func check(_ ok: Bool, _ what: String, program: String, debugShown: Bool, _ sink: ReportSink) {
    checks += 1
    if ok {
      store("\(program): ok: \(what)")
      if debugShown { sink(Self.debug, "\(program): ok: \(what)") }
      return
    }
    failures += 1
    failedNames.append(what)
    if !replayed {
      replayed = true
      if !debugShown { for line in held { sink(Self.error, line) } }
    }
    sink(Self.error, "\(program): FAILED: \(what)")
  }

  /// The program's last line, at INFO: `<program>: passed (N checks)`, or `<program>: FAILED, N checks` (N the
  /// failures). Returns the exit code: 0 if nothing failed.
  func summary(program: String, _ sink: ReportSink) -> Int64 {
    if failures == 0 {
      sink(Self.info, "\(program): passed (\(checks) checks)")
      return 0
    }
    sink(Self.info, "\(program): FAILED, \(failures) checks")
    return 1
  }
}
