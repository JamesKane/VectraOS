// SPDX-License-Identifier: BSD-3-Clause

// A native test program's report (D209), compiled into each with
// user/test/report/Report.swift (kernel-athanor/*.cmake, cmake/Tier1.cmake):
// `check` says a check, `ok:` at DEBUG and `FAILED:` at ERROR, `note` keeps
// a line of detail (DEBUG; the last 128 are printed at ERROR on the first
// failure), `finish` prints the one INFO summary line and gives the exit
// code (test(6)'s report). The program's name is the service's, its first
// argument's last element.

import Sys

nonisolated(unsafe) var testReport = TestReport()

/// Checks made, and those that failed.
var checks: Int {
  get { testReport.checks }
  set { testReport.checks = newValue }
}
var failures: Int {
  get { testReport.failures }
  set { testReport.failures = newValue }
}

/// The program's name, as the launcher started it: its first argument's
/// last element (bytes: tier 0 has no grapheme tables).
let program: String = {
  let path = Array((Startup.current.args.first ?? "test").utf8)
  return String(decoding: path[(path.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0)...], as: UTF8.self)
}()

/// A line at the severity its number says (log.h's).
func reportLine(_ severity: UInt8, _ text: String) {
  if severity >= Log.Severity.error {
    Log.error(text)
  } else if severity >= Log.Severity.warning {
    Log.warning(text)
  } else if severity >= Log.Severity.info {
    Log.info(text)
  } else {
    Log.debug(text)
  }
}

/// What a check's line says first, for a program that tells its checks apart by a section (the codec under test).
nonisolated(unsafe) var checkTag = ""

func check(_ ok: Bool, _ what: String) { reportCheck(ok, what) }

/// With the argument `aloud` every line is said, the checks that pass and the detail too: for a board, where the run may be all there is.
func aloudIfAsked() {
  for a in Startup.current.args.dropFirst() where a.utf8.elementsEqual("aloud".utf8) { Log.level = Log.Severity.debug }
}

/// `check`, for a type that has a method of that name.
func reportCheck(_ ok: Bool, _ what: String) {
  testReport.check(ok, checkTag + what, program: program, debugShown: Log.enabled(Log.Severity.debug), reportLine)
}

/// A line of detail: DEBUG, and kept for a failure's sake (the last 128). Not for a check's own line.
func note(_ line: String) {
  testReport.keep(line, debugShown: Log.enabled(Log.Severity.debug), reportLine)
}

/// The program's last line (INFO): `<name>: passed (N checks)` or `<name>: FAILED, N checks`. The exit code.
func finish() -> UInt64 { UInt64(testReport.summary(program: program, reportLine)) }

/// Until `ok`, or `seconds`: whether it came, looked at every 50 ms.
func within(_ seconds: Int, _ ok: () -> Bool) -> Bool {
  let end = Clock.monotonic() + Int64(seconds) * 1_000_000_000
  while Clock.monotonic() < end {
    if ok() { return true }
    sleep(until: Clock.monotonic() + 50_000_000)
  }
  return ok()
}
