// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md), of what bin/virtio-gpu waits by.

import Testing
import VirtioGPU

/// A request the device hasn't answered keeps the area, so none overwrites it
/// and no late answer is another's.
@Test func theRequestAreaIsTheDevicesUntilItAnswers() {
  var area = GPU.RequestArea()
  let first = area.begin(), second = area.begin()
  #expect(first && !second && area.inFlight)
  area.answered()
  let third = area.begin()
  #expect(third)
}

/// A wait for a fence slot that never frees ends at its one deadline.
@Test func aWaitThatNeverSucceedsEnds() {
  var time: Int64 = 0, waits = 0
  let got: Int? = GPU.take(within: 100, now: { time }, { nil }, wait: { deadline in
    waits += 1
    time += 10
    return time < deadline && waits < 1000
  })
  #expect(got == nil && waits == 10)
}

/// One context can't hold every slot.
@Test func aContextHoldsAtMostItsShare() {
  var held: [UInt32?] = [1, 1, nil, 2]
  #expect(GPU.freeSlot(4, context: 1, share: 2) { held[$0] } == nil)
  #expect(GPU.freeSlot(4, context: 2, share: 2) { held[$0] } == 2)
  held[2] = 2
  #expect(GPU.freeSlot(4, context: 3, share: 2) { held[$0] } == nil)
}

/// A client's sync value past a counter's range is raised to the range's end.
@Test func aHugeSyncValueDoesNotTrap() {
  #expect(GPU.counterStep(to: .max, from: 0) == .max)
  #expect(GPU.counterStep(to: 5, from: 3) == 2)
  #expect(GPU.counterStep(to: 3, from: 3) == nil)
}

/// Pages are unpinned only on the device's word that it has let go.
@Test func aResourceIsReleasedOnlyByItsAnswer() {
  func answer(_ type: UInt32) -> [UInt8] {
    [UInt8(type & 0xFF), UInt8(type >> 8), 0, 0] + [UInt8](repeating: 0, count: 20)
  }
  #expect(GPU.released(answer(GPU.Response.okNoData)) && GPU.released(answer(GPU.Response.invalidResource)))
  #expect(!GPU.released(answer(GPU.Response.errorBase)) && !GPU.released([]))
}
