// SPDX-License-Identifier: BSD-3-Clause

@testable import TestReporting
import Testing

@Test func failedChecksAreNamedForTheCallerToAskAbout() {
  var report = TestReport()
  var lines: [String] = []
  report.check(false, "mali-0 probes", program: "p", debugShown: false) { _, text in lines.append(text) }
  report.check(true, "other", program: "p", debugShown: false) { _, text in lines.append(text) }
  report.check(false, "zhouyi-0 runs", program: "p", debugShown: false) { _, text in lines.append(text) }
  #expect(report.failedNames == ["mali-0 probes", "zhouyi-0 runs"])
  #expect(report.checks == 3 && report.failures == 2)
  #expect(lines == ["p: FAILED: mali-0 probes", "p: FAILED: zhouyi-0 runs"])
}
