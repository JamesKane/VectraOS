// SPDX-License-Identifier: BSD-3-Clause

@testable import TestReporting
import Testing

/// What a sink saw: severity and text, in order.
final class Seen {
  var lines: [(UInt8, String)] = []
  func sink(_ severity: UInt8, _ text: String) { lines.append((severity, text)) }
  var texts: [String] { lines.map { $0.1 } }
}

@Test func aPassingRunSaysOneLineAtInfo() {
  var report = TestReport()
  let seen = Seen()
  report.check(true, "a", program: "x-test", debugShown: false, seen.sink)
  report.check(true, "b", program: "x-test", debugShown: false, seen.sink)
  #expect(seen.lines.isEmpty)
  let code = report.summary(program: "x-test", seen.sink)
  #expect(code == 0)
  #expect(seen.lines.count == 1)
  #expect(seen.lines[0].0 == TestReport.info)
  #expect(seen.texts == ["x-test: passed (2 checks)"])
}

@Test func debugShowsEachCheckAndDetailAtDebug() {
  var report = TestReport()
  let seen = Seen()
  report.keep("x-test: caps: 4", debugShown: true, seen.sink)
  report.check(true, "a", program: "x-test", debugShown: true, seen.sink)
  #expect(seen.texts == ["x-test: caps: 4", "x-test: ok: a"])
  #expect(seen.lines.allSatisfy { $0.0 == TestReport.debug })
}

@Test func theFirstFailurePrintsTheBufferAtErrorThenItsLine() {
  var report = TestReport()
  let seen = Seen()
  report.keep("x-test: detail one", debugShown: false, seen.sink)
  report.check(true, "a", program: "x-test", debugShown: false, seen.sink)
  report.check(false, "b", program: "x-test", debugShown: false, seen.sink)
  #expect(seen.texts == ["x-test: detail one", "x-test: ok: a", "x-test: FAILED: b"])
  #expect(seen.lines.allSatisfy { $0.0 == TestReport.error })
  // A later failure prints only itself.
  report.check(false, "c", program: "x-test", debugShown: false, seen.sink)
  #expect(seen.texts.count == 4 && seen.texts[3] == "x-test: FAILED: c")
  let code = report.summary(program: "x-test", seen.sink)
  #expect(code == 1)
  #expect(seen.lines.last?.0 == TestReport.info)
  #expect(seen.texts.last == "x-test: FAILED, 2 checks")
}

@Test func aFailureAfterDebugShowedTheBufferDoesNotRepeatIt() {
  var report = TestReport()
  let seen = Seen()
  report.keep("x-test: detail", debugShown: true, seen.sink)
  report.check(false, "b", program: "x-test", debugShown: true, seen.sink)
  #expect(seen.texts == ["x-test: detail", "x-test: FAILED: b"])
  #expect(seen.lines[1].0 == TestReport.error)
}

@Test func theBufferHoldsTheLast128LinesOldestFirst() {
  var report = TestReport()
  let seen = Seen()
  for i in 0..<300 { report.keep("line \(i)", debugShown: false, seen.sink) }
  #expect(report.held.count == 128)
  #expect(report.held.first == "line 172" && report.held.last == "line 299")
  report.check(false, "b", program: "p", debugShown: false, seen.sink)
  #expect(seen.texts.count == 129)
  #expect(seen.texts[0] == "line 172" && seen.texts[127] == "line 299" && seen.texts[128] == "p: FAILED: b")
}

@Test func detailAfterAFailureIsSaidAtError() {
  var report = TestReport()
  let seen = Seen()
  report.check(false, "a", program: "x-test", debugShown: false, seen.sink)
  report.keep("x-test: status: state running", debugShown: false, seen.sink)
  report.check(true, "b", program: "x-test", debugShown: false, seen.sink)
  #expect(seen.texts == ["x-test: FAILED: a", "x-test: status: state running"])
  #expect(seen.lines.allSatisfy { $0.0 == TestReport.error })
}
