// SPDX-License-Identifier: BSD-3-Clause

// Checks of findings from the review of Taisce's interface (docs/review.md,
// wave 3). Each fails until its finding is fixed. Those that would trap the
// test process run in an exit test.

@testable import Taisce
import Testing

/// The whole of a stream from `from` to `to`.
func streamOf(_ x: inout FileSystem<MemoryDevice>, from: SnapshotRecord?, to: SnapshotRecord) throws -> [UInt8] {
  var s = try x.send(from: from, to: to)
  var out: [UInt8] = []
  while true {
    let b = try x.read(&s, max: 1 << 16)
    if b.isEmpty { return out }
    out += b
  }
}

/// `stream` without its last record (the end: a kind, a length, a count).
func withoutEnd(_ stream: [UInt8]) -> [UInt8] { Array(stream.dropLast(13)) }

@Suite struct TaisceReviewFindSend {
  @Test func aSecondDirectoryDoesNotTakeTheFirstOnesFiles() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, n("bytes"), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let x = try b.create(root, n("x"), .directory, mode: 0o755, now: 2)
    let y = try b.create(root, n("y"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: x)
    try transfer(&a, from: nil, to: one, &b, into: y)
    #expect(try b.list(x).map { $0.entry.name } == [n("f")], "x lost what it held")
    #expect(try b.list(y).map { $0.entry.name } == [n("f")])
  }

  @Test func aUsersMovedCopyStaysWhereItWasPut() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, n("bytes"), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    let mine = try b.create(root, n("mine"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    try b.rename(into, n("f"), mine, n("kept"), now: 3)
    try a.unlink(root, n("f"), now: 4)
    let two = try a.takeSnapshot(now: noon + 1)
    try transfer(&a, from: one, to: two, &b, into: into)
    #expect((try? b.lookup(mine, n("kept"))) != nil, "the incremental deleted a file outside the directory received into")
  }

  @Test func aFileRemovedOnTheReceiverIsNotMadeAgainAsHoles() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 20_000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    try b.unlink(into, n("f"), now: 3)
    try a.write(f, offset: 16_384, n("changed"), now: 4)
    let two = try a.takeSnapshot(now: noon + 1)
    // Refusing is right; taking it and holding other bytes than sent isn't.
    do { try transfer(&a, from: one, to: two, &b, into: into) } catch { return }
    let got = try b.read(try b.lookup(into, n("f")), offset: 0, count: 20_000)
    #expect(Array(got.prefix(16)) == Array(pattern(1, 20_000).prefix(16)))
  }

  /// A failed 1→2, then 1→3: what 2 made and 3 hasn't is left staged.
  @Test func aLaterStreamFinishesAfterAFailedOne() throws {
    var a = try newFS()
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    _ = try a.create(root, n("brief"), .file, mode: 0o644, now: 3)
    let two = try a.takeSnapshot(now: noon + 1)
    var r = b.receiver(into: into)
    try b.receive(&r, withoutEnd(try streamOf(&a, from: one, to: two)), now: 4)
    try a.unlink(root, n("brief"), now: 5)
    let three = try a.takeSnapshot(now: noon + 2)
    #expect(throws: Never.self) { try transfer(&a, from: one, to: three, &b, into: into) }
    #expect(throws: Never.self, "nor the next try") { try transfer(&a, from: one, to: three, &b, into: into) }
  }

  @Test func aDataRecordPastTheLargestOffsetIsRefused() async {
    await #expect(processExitsWith: .success) {
      var a = try newFS()
      let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
      try a.write(f, offset: 0, n("0123456789"), now: 2)
      let one = try a.takeSnapshot(now: noon)
      var stream = try streamOf(&a, from: nil, to: one)
      // The data record: kind 3, length, ino, offset, then the bytes.
      var at = 0
      while stream[at] != 3 {
        at += 5 + (0..<4).reduce(0) { $0 | Int(stream[at + 1 + $1]) << (8 * $1) }
      }
      for i in 0..<8 { stream[at + 13 + i] = 0xFF }
      var b = try newFS()
      let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
      var r = b.receiver(into: into)
      #expect(throws: TaisceError.self) { try b.receive(&r, stream, now: 3) }
    }
  }

  /// A record says its length first: one no sender makes is refused at
  /// once, not gathered up to 4 GiB.
  @Test func aRecordOfAnyLengthIsNotGathered() throws {
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    var r = b.receiver(into: into)
    #expect(throws: TaisceError.self) { try b.receive(&r, [1, 0xFF, 0xFF, 0xFF, 0xFF], now: 3) }
  }

  @Test func aSnapshotDeletedMidSendIsNotCalledCorruption() throws {
    var a = try newFS()
    for i in 0..<400 {
      let f = try a.create(root, n("f\(i)"), .file, mode: 0o644, now: 2)
      try a.write(f, offset: 0, pattern(UInt8(i % 200), 9000), now: 2)
    }
    let one = try a.takeSnapshot(now: noon)
    var s = try a.send(from: nil, to: one)
    _ = try a.read(&s, max: 100)
    for i in 0..<400 { try a.unlink(root, n("f\(i)"), now: 3) }
    try a.deleteSnapshot(one)
    for i in 0..<400 {
      let f = try a.create(root, n("g\(i)"), .file, mode: 0o644, now: 4)
      try a.write(f, offset: 0, pattern(UInt8(i % 100), 9000), now: 4)
      if i % 50 == 0 { try a.sync() }
    }
    var failure: TaisceError? = nil
    do { while try !a.read(&s, max: 1 << 16).isEmpty {} } catch let e as TaisceError { failure = e }
    if case .corrupt = failure { Issue.record("a deleted snapshot's stream reads as \(failure!)") }
  }
}

@Suite struct TaisceReviewFindQuery {
  @Test func aLargeDecimalWithAUnitIsRefused() async {
    await #expect(processExitsWith: .success) {
      _ = try? Query(n("size > 99999999999.5TB"))
    }
  }

  @Test func aYearPastTheClocksRangeIsRefused() async {
    await #expect(processExitsWith: .success) {
      _ = try? Query(n("mtime < 9999-01-01"))
    }
  }

  @Test func deepParenthesesAreRefused() async {
    await #expect(processExitsWith: .success) {
      _ = try? Query([UInt8](repeating: 0x28, count: 60_000))
    }
  }

  @Test func deepNegationIsRefused() async {
    await #expect(processExitsWith: .success) {
      _ = try? Query([UInt8](repeating: 0x21, count: 60_000) + n("size > 1"))
    }
  }

  @Test func aRemovedNodeLeavesANegatedLiveQuery() throws {
    var fs = try newFS()
    _ = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    var live = try fs.live(n("!(size > 100)"), scan: true)
    let f = try fs.lookup(root, n("f"))
    try fs.unlink(root, n("f"), now: 3)
    _ = try fs.update(&live)
    #expect(!live.results.contains(f), "the removed file is still a result")
  }

  @Test func anUnlinkedOpenFileIsNotAResult() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    try fs.write(f, offset: 0, n("x"), now: 2)
    fs.opened(f)
    try fs.unlink(root, n("f"), now: 3)
    #expect(try fs.query(n("size > 0")) == [])
  }

  @Test func aNaNEqualsNoInteger() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    try fs.setAttribute(f, n("user:x"), .double(.nan), now: 2)
    #expect(try fs.query(n("user:x == 5"), scan: true) == [])
  }

  /// A live query stored before the journal was trimmed and the volume
  /// mounted again: its place must not be given to other records.
  @Test func journalNumbersAreNotUsedTwice() throws {
    var fs = try newFS()
    for i in 0..<5 { _ = try fs.create(root, n("f\(i)"), .file, mode: 0o644, now: 2) }
    let before = fs.nextSeq
    try fs.trimJournal(through: before - 1)
    try fs.sync()
    var again = try FileSystem.mount(fs.engine.store.volume.device)
    _ = try again.create(root, n("after"), .file, mode: 0o644, now: 3)
    #expect(again.nextSeq > before)
  }

  @Test func aLongValueCanBeIndexedLater() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    try fs.setAttribute(f, n("user:b"), .bytes([UInt8](repeating: 0, count: 1000)), now: 2)
    try fs.declareIndex(n("user:b"), .bytes)
    #expect(throws: Never.self) { while try !fs.backfill(budget: 64) {} }
  }

  @Test func aLongValueCanBeSetOnAnIndexedAttribute() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    try fs.declareIndex(n("user:b"), .bytes)
    #expect(throws: Never.self) {
      try fs.setAttribute(f, n("user:b"), .bytes([UInt8](repeating: 0, count: 1000)), now: 2)
    }
  }

  /// The stuck back-fill then stops every receive: receiving back-fills
  /// whatever is building first.
  @Test func aStuckIndexDoesNotStopReceiving() throws {
    var a = try newFS()
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let f = try b.create(root, n("f"), .file, mode: 0o644, now: 2)
    try b.setAttribute(f, n("user:b"), .bytes([UInt8](repeating: 0, count: 1000)), now: 2)
    try b.declareIndex(n("user:b"), .bytes)
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    #expect(throws: Never.self) { try transfer(&a, from: nil, to: one, &b, into: into) }
  }


  /// A change refused on a snapshot's view takes no journal number.
  @Test func aRefusedChangeLeavesNoGapInTheJournal() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    let s = try fs.takeSnapshot(now: noon)
    let before = fs.nextSeq
    try fs.withSnapshot(s) { (v: inout FileSystem<MemoryDevice>) throws(TaisceError) in
      do throws(TaisceError) { try v.setAttributes(f, mode: 0o600, now: 3) } catch .readOnly {}
    }
    #expect(fs.nextSeq == before)
  }
}

@Suite struct TaisceReviewFindFiles {
  @Test func anOrphanIsNotGivenANameAndThenFreed() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    fs.opened(f)
    try fs.unlink(root, n("f"), now: 3)
    // Refusing is right (POSIX: ENOENT); else the name must outlive the close.
    do { try fs.link(f, root, n("g"), now: 4) } catch { return }
    try fs.closed(f)
    #expect(throws: Never.self) { _ = try fs.stat(try fs.lookup(root, n("g"))) }
    #expect(throws: Never.self) { try fs.check() }
  }

  @Test func theLargestSizeDoesNotTrapTheCheck() async {
    await #expect(processExitsWith: .success) {
      var fs = try newFS()
      let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
      try fs.write(f, offset: 0, n("x"), now: 2)
      if (try? fs.truncate(f, size: .max, now: 3)) != nil { _ = try? fs.check() }
    }
  }

  @Test func theLargestSizeDoesNotTrapASend() async {
    await #expect(processExitsWith: .success) {
      var fs = try newFS()
      let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
      if (try? fs.truncate(f, size: .max, now: 3)) != nil {
        let s = try fs.takeSnapshot(now: noon)
        var stream = try fs.send(from: nil, to: s)
        // The header, the root, then the file's node: not every block.
        _ = try? fs.read(&stream, max: 1)
        _ = try? fs.read(&stream, max: 200)
      }
    }
  }

  @Test func aWritePastTheLargestOffsetIsRefused() async {
    await #expect(processExitsWith: .success) {
      var fs = try newFS()
      let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
      _ = try? fs.write(f, offset: .max - 2, n("abcdef"), now: 3)
    }
  }
}

 struct TaisceReviewFindNames {
  /// A user's own index of the receiver's name, of another kind.
  @Test func aUsersIndexDoesNotBreakReceiving() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 20_000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    try b.declareIndex(n("sys:sent-ino"), .string)
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    try a.write(f, offset: 16_384, n("changed"), now: 4)
    let two = try a.takeSnapshot(now: noon + 1)
    do { try transfer(&a, from: one, to: two, &b, into: into) } catch { return }
    let got = try b.read(try b.lookup(into, n("f")), offset: 0, count: 16)
    #expect(got == Array(pattern(1, 20_000).prefix(16)))
  }
}

/// The same from a superblock's own bytes (`Superblock.decode` hands them
/// to `Keybag.decode`): slot 0's iterations at byte 4, its address at 200.
@Suite struct TaisceReviewFindKeyBytes {
  static func slotBytes() -> [UInt8] {
    let key = VolumeKey([UInt8](repeating: 1, count: 32))
    return Keybag([.passphrase(n("p"), key: key, salt: [UInt8](repeating: 2, count: 32), iterations: 1)]).encode()
  }

  @Test func noIterationsReadFromDiskDoesNotTrapUnlock() async {
    await #expect(processExitsWith: .success) {
      var b = TaisceReviewFindKeyBytes.slotBytes()
      for i in 4..<8 { b[i] = 0 }
      _ = Keybag.decode(b, at: 0).unlock(n("p"))
    }
  }

  @Test func anAddressReadFromDiskDoesNotTrapUnlock() async {
    await #expect(processExitsWith: .success) {
      var b = TaisceReviewFindKeyBytes.slotBytes()
      for i in 200..<256 { b[i] = 0xFF }
      _ = Keybag.decode(b, at: 0).unlock(n("p"))
    }
  }
}
