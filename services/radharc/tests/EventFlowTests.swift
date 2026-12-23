// SPDX-License-Identifier: BSD-3-Clause

// A writer stops at the limit of events the kernel says are unread and goes on when the count has fallen; a reader that
// says it has read what it hasn't gains nothing, and one that reads is never stopped (D213).

import Radharc
import Testing

@Test func aWriterStopsAtTheLimitAndGoesOnWhenTheKernelSaysSo() {
  var f = EventFlow()
  for _ in 0..<EventFlow.limit - 1 { f.sent() }
  #expect(!f.behind && !f.needsCount)
  f.sent()
  #expect(f.behind && f.needsCount)
  // The reader read `report` of them: the kernel's count falls.
  f.counted(Int(EventFlow.limit - EventFlow.report))
  #expect(!f.behind && f.unheard == EventFlow.limit - EventFlow.report)
}

@Test func aBatchThatWouldPassTheLimitIsSeenBeforeItIsWritten() {
  var f = EventFlow()
  #expect(!f.passes(with: Int(EventFlow.limit)) && f.passes(with: Int(EventFlow.limit) + 1))
  for _ in 0..<EventFlow.limit - 2 { f.sent() }
  #expect(!f.passes(with: 2) && f.passes(with: 3))
  for _ in 0..<10 { f.sent() }
  #expect(f.passes(with: 1) && !f.passes(with: 0))
}

@Test func aReaderThatSaysItReadWhatItHasNotGainsNothing() {
  var f = EventFlow()
  for _ in 0..<EventFlow.limit { f.sent() }
  #expect(f.behind)
  f.heard(.max)  // only a reason to ask the kernel
  #expect(f.behind && f.needsCount)
  f.counted(Int(EventFlow.limit))  // the kernel: none were taken
  #expect(f.behind && !f.told)
  f.counted(0)
  #expect(!f.behind && f.unheard == 0)
  f.counted(-1)
  #expect(f.unheard == 0)
}

@Test func aReaderThatReadsIsNeverStopped() {
  var f = EventFlow()
  var r = EventReader()
  var unread = 0  // what the kernel would say
  var counts = 0
  for _ in 0..<10_000 {
    #expect(!f.behind)
    f.sent()
    unread += 1
    if let n = r.read() {
      unread -= Int(n)
      f.heard(n)
    }
    if f.needsCount {
      f.counted(unread)
      counts += 1
    }
  }
  // One count for each report, none besides.
  #expect(counts == 10_000 / Int(EventFlow.report) && f.unheard < EventFlow.report)
}
