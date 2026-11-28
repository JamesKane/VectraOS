// SPDX-License-Identifier: BSD-3-Clause

// A window's presents (D184, Presents.swift): FIFO's order and credits as
// before, and mailbox's replacing, the release of a replaced present's
// images, and the latch that takes the newest drawn present.

import Radharc
import Testing

/// A present of `number` reading `images`, drawn once its acquire counters reach `number`.
func present(_ number: Int64, _ images: [UInt32]) -> QueuedPresent {
  QueuedPresent(seq: 1, size: (64, 64), layers: images.map { Layer(image: $0, rect: Rect(x: 0, y: 0, width: 64, height: 64)) },
                damage: nil, acquire: number, number: number, used: images)
}

/// The presents numbered `drawn` are drawn.
func drawn(_ numbers: [Int64]) -> (QueuedPresent) -> Bool { { q in numbers.contains(q.number) } }

@Test func fifoQueuesItsLatencyAndShowsInOrder() {
  var w = WindowPresents()
  var r: [ImageRelease] = []
  #expect(w.take(present(1, [1]), drawn: drawn([]), releases: &r))
  // Latency 1: a second present waits for the first's frame.
  #expect(!w.take(present(2, [2]), drawn: drawn([]), releases: &r))
  #expect(w.credits == 0)
  w.latency = 2
  #expect(w.take(present(2, [2]), drawn: drawn([]), releases: &r))
  // Not drawn: nothing to show.
  #expect(w.latch(drawn: drawn([2]), releases: &r) == nil)
  #expect(w.latch(drawn: drawn([1, 2]), releases: &r)?.number == 1)
  #expect(r.isEmpty && w.credits == 1)
  // The next takes the first's place on the screen, and its image is free from that present on.
  #expect(w.latch(drawn: drawn([1, 2]), releases: &r)?.number == 2)
  #expect(r == [ImageRelease(image: 1, value: 1)])
  #expect(w.replaced == 0 && w.taken == 2)
}

@Test func fifoKeepsAnImageAQueuedPresentStillReads() {
  var w = WindowPresents()
  w.latency = 3
  var r: [ImageRelease] = []
  for (n, i) in [(1, 1), (2, 2), (3, 1)] as [(Int64, UInt32)] { #expect(w.take(present(n, [i]), drawn: drawn([]), releases: &r)) }
  let all = drawn([1, 2, 3])
  _ = w.latch(drawn: all, releases: &r)
  _ = w.latch(drawn: all, releases: &r)
  // Image 1 left the screen, but present 3 reads it again.
  #expect(r.isEmpty)
  _ = w.latch(drawn: all, releases: &r)
  #expect(r == [ImageRelease(image: 2, value: 2)])
}

@Test func aDrawnMailboxPresentReplacesTheQueuedOneAtOnce() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  #expect(w.take(present(1, [1]), drawn: drawn([1]), releases: &r))
  _ = w.latch(drawn: drawn([1]), releases: &r)
  // Faster than the vblank: each drawn present replaces the one queued, whose image is free when the call returns.
  #expect(w.take(present(2, [2]), drawn: drawn([1, 2]), releases: &r) && r.isEmpty)
  for n in Int64(3)...20 {
    r = []
    let image = UInt32(2 + n % 2)  // 3, 2, 3, 2, ...
    #expect(w.take(present(n, [image]), drawn: drawn(Array(1...n)), releases: &r), "never refused")
    #expect(r == [ImageRelease(image: image == 2 ? 3 : 2, value: n - 1)])
    #expect(w.queue.count == 1 && w.credits == 2)
  }
  #expect(w.replaced == 18)
  // The vblank shows the last; image 1 leaves the screen.
  r = []
  #expect(w.latch(drawn: drawn(Array(1...20)), releases: &r)?.number == 20)
  #expect(r == [ImageRelease(image: 1, value: 1)])
}

@Test func aMailboxPresentNotYetDrawnKeepsTheDrawnOneBeforeIt() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  #expect(w.take(present(1, [1]), drawn: drawn([1]), releases: &r))
  #expect(w.take(present(2, [2]), drawn: drawn([1]), releases: &r))
  // Present 2 isn't drawn: present 1 stays, to be shown if 2 isn't drawn by the vblank.
  #expect(w.queue.map { $0.number } == [1, 2] && r.isEmpty)
  #expect(w.latch(drawn: drawn([1]), releases: &r)?.number == 1)
  #expect(w.queue.map { $0.number } == [2] && w.replaced == 0)
  // Drawn by the next, which shows it.
  #expect(w.latch(drawn: drawn([1, 2]), releases: &r)?.number == 2)
  #expect(r == [ImageRelease(image: 1, value: 1)])
}

@Test func theNextPresentReplacesWhatTheNewestDrawnOneDoes() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  _ = w.take(present(1, [1]), drawn: drawn([1]), releases: &r)
  _ = w.take(present(2, [2]), drawn: drawn([1]), releases: &r)
  // By present 3, 2 is drawn: 1 goes, 2 stays until 3 is drawn.
  #expect(w.take(present(3, [3]), drawn: drawn([1, 2]), releases: &r))
  #expect(w.queue.map { $0.number } == [2, 3] && r == [ImageRelease(image: 1, value: 1)] && w.replaced == 1)
  // The latch takes the newest drawn and replaces those before it.
  r = []
  #expect(w.latch(drawn: drawn([1, 2, 3]), releases: &r)?.number == 3)
  #expect(r == [ImageRelease(image: 2, value: 2)] && w.replaced == 2 && w.queue.isEmpty)
}

@Test func mailboxRefusesAFourthPresentNoneOfWhichIsDrawn() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  for n in Int64(1)...3 { #expect(w.take(present(n, [UInt32(n)]), drawn: drawn([]), releases: &r)) }
  #expect(w.credits == 0)
  #expect(!w.take(present(4, [4]), drawn: drawn([]), releases: &r))
  #expect(w.queue.count == 3 && w.taken == 3 && r.isEmpty)
  // Once one is drawn there is room again.
  #expect(w.take(present(4, [4]), drawn: drawn([2]), releases: &r))
  #expect(w.queue.map { $0.number } == [2, 3, 4] && r == [ImageRelease(image: 1, value: 1)])
}

@Test func aReplacedPresentsImageOnTheScreenStaysRead() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  _ = w.take(present(1, [1, 9]), drawn: drawn([1]), releases: &r)
  _ = w.latch(drawn: drawn([1]), releases: &r)
  // Present 2 reads image 9 too (a layer over both), and is replaced by 3, which doesn't.
  _ = w.take(present(2, [2, 9]), drawn: drawn([1]), releases: &r)
  #expect(w.take(present(3, [3]), drawn: drawn([1, 2, 3]), releases: &r))
  // Image 9 is still on the screen (present 1): only 2 is free.
  #expect(r == [ImageRelease(image: 2, value: 2)])
  r = []
  _ = w.latch(drawn: drawn([1, 2, 3]), releases: &r)
  // Now nothing reads 9: free from the last present that read it, 2.
  #expect(r.contains(ImageRelease(image: 9, value: 2)) && r.contains(ImageRelease(image: 1, value: 1)))
}

@Test func takingBackAnImageOnTheScreenFreesIt() {
  var w = WindowPresents()
  var r: [ImageRelease] = []
  _ = w.take(present(1, [1]), drawn: drawn([1]), releases: &r)
  // Queued, not yet shown: nothing to raise.
  #expect(w.remove(image: 1) == nil)
  #expect(!w.take(present(2, [2]), drawn: drawn([1, 2]), releases: &r))
  _ = w.latch(drawn: drawn([1, 2]), releases: &r)
  #expect(w.remove(image: 1) == ImageRelease(image: 1, value: 1))
}

@Test func aReplacedPresentsDamageIsAddedToTheNextOnes() {
  var w = WindowPresents()
  w.mode = .mailbox
  var r: [ImageRelease] = []
  func damaged(_ n: Int64, _ d: Rect?) -> QueuedPresent {
    var p = present(n, [UInt32(n)])
    p.damage = d
    return p
  }
  _ = w.take(damaged(1, nil), drawn: drawn([1]), releases: &r)
  _ = w.latch(drawn: drawn([1]), releases: &r)
  // 2 changed the top left, 3 the bottom right: 3, replacing 2, names both.
  _ = w.take(damaged(2, Rect(x: 0, y: 0, width: 8, height: 8)), drawn: drawn([1, 2]), releases: &r)
  _ = w.take(damaged(3, Rect(x: 56, y: 56, width: 8, height: 8)), drawn: drawn([1, 2, 3]), releases: &r)
  #expect(w.queue.map { $0.number } == [3] && w.queue[0].damage == Rect(x: 0, y: 0, width: 64, height: 64))
  // Replaced at the latch: the same, and one with no damage makes it all.
  _ = w.take(damaged(4, Rect(x: 0, y: 0, width: 8, height: 8)), drawn: drawn([1, 2, 3]), releases: &r)
  #expect(w.queue.map { $0.number } == [3, 4])
  #expect(w.latch(drawn: drawn([1, 2, 3, 4]), releases: &r)?.damage == Rect(x: 0, y: 0, width: 64, height: 64))
  _ = w.take(damaged(5, nil), drawn: drawn([1, 2, 3, 4]), releases: &r)
  _ = w.take(damaged(6, Rect(x: 0, y: 0, width: 8, height: 8)), drawn: drawn([1, 2, 3, 4, 5, 6]), releases: &r)
  #expect(w.queue.map { $0.number } == [6] && w.queue[0].damage == nil)
}
