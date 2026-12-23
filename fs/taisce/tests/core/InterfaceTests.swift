// SPDX-License-Identifier: BSD-3-Clause

// Taisce's interface (docs/review.md, wave 3): what a stream, a query, a
// name, a size or a keybag may not do. Those that would trap the test
// process run in an exit test.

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

@Suite struct TaisceInterfaceSend {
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
    #expect(throws: TaisceError.diverged) { try transfer(&a, from: one, to: two, &b, into: into) }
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
    try expectSame(&a, three, root, &b, into)
    // It's in: the same stream again builds on what's no longer held.
    #expect(throws: TaisceError.invalid) { try transfer(&a, from: one, to: three, &b, into: into) }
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

  @Test func aSnapshotBeingSentIsNotDeleted() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(3, 100_000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    let two = try a.takeSnapshot(now: noon + 1)
    var s = try a.send(from: one, to: two)
    _ = try a.read(&s, max: 10)
    #expect(a.isBeingSent(one) && a.isBeingSent(two))
    #expect(throws: TaisceError.busy) { try a.deleteSnapshot(one) }
    #expect(throws: TaisceError.busy) { try a.deleteSnapshot(two) }
    while try !a.read(&s, max: 1 << 16).isEmpty {}
    // Ended: released, though the stream is still held.
    try a.deleteSnapshot(one)
    do {
      var dropped = try a.send(from: nil, to: two)
      _ = try a.read(&dropped, max: 10)
      #expect(throws: TaisceError.busy) { try a.deleteSnapshot(two) }
    }
    try a.deleteSnapshot(two)
  }
}

@Suite struct TaisceInterfaceQuery {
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

  @Test func aNodeThatNeverMatchedIsNotAddedWhenRemoved() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    var live = try fs.live(n("!(size < 100)"), scan: true)
    #expect(!live.results.contains(f))
    try fs.unlink(root, n("f"), now: 3)
    let updates = try fs.update(&live)
    #expect(!updates.contains { if case .added(f, _) = $0 { true } else { false } })
    #expect(!live.results.contains(f))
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

@Suite struct TaisceInterfaceFiles {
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

 struct TaisceInterfaceNames {
  /// A user's own index of the receiver's name, of another kind.
  @Test func aUsersIndexDoesNotBreakReceiving() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 20_000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    #expect(throws: TaisceError.invalid) { try b.declareIndex(n("sys:sent-ino"), .string) }
    try b.declareIndex(n("sys:other"), .string)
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
@Suite struct TaisceInterfaceKeyBytes {
  static func slotBytes() -> [UInt8] {
    let key = VolumeKey([UInt8](repeating: 1, count: 32))
    return Keybag([.passphrase(n("p"), key: key, salt: [UInt8](repeating: 2, count: 32), iterations: 1)]).encode()
  }

  @Test func noIterationsReadFromDiskDoesNotTrapUnlock() async {
    await #expect(processExitsWith: .success) {
      var b = TaisceInterfaceKeyBytes.slotBytes()
      for i in 4..<8 { b[i] = 0 }
      _ = Keybag.decode(b, at: 0).unlock(n("p"))
    }
  }

  @Test func anAddressReadFromDiskDoesNotTrapUnlock() async {
    await #expect(processExitsWith: .success) {
      var b = TaisceInterfaceKeyBytes.slotBytes()
      for i in 200..<256 { b[i] = 0xFF }
      _ = Keybag.decode(b, at: 0).unlock(n("p"))
    }
  }
}

@Suite struct TaisceInterfaceReceive {
  @Test func theReservedNamesAreRefused() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    #expect(throws: TaisceError.invalid) { try fs.setAttribute(f, n("sys:sent-ino"), .uint64(1), now: 2) }
    #expect(throws: TaisceError.invalid) { try fs.removeAttribute(f, n("sys:sent-from"), now: 2) }
    #expect(throws: TaisceError.invalid) { try fs.declareIndex(n("sys:sent-x"), .bytes) }
    try fs.setAttribute(f, n("sys:type"), .string(n("text/plain")), now: 2)
    // And in a stream: an attribute record renamed to one is refused.
    try fs.setAttribute(f, n("user:abcdefgh"), .uint64(1), now: 2)
    let one = try fs.takeSnapshot(now: noon)
    var stream = try streamOf(&fs, from: nil, to: one)
    let from = n("user:abcdefgh"), to = n("sys:sent-zzzz")
    let at = try #require((0..<(stream.count - from.count)).first { Array(stream[$0..<($0 + from.count)]) == from })
    stream.replaceSubrange(at..<(at + from.count), with: to)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    var r = b.receiver(into: into)
    #expect(throws: TaisceError.invalid) { try b.receive(&r, stream, now: 3) }
  }

  @Test func aStreamOfVersionOneIsNamedSo() throws {
    var a = try newFS()
    let one = try a.takeSnapshot(now: noon)
    var stream = try streamOf(&a, from: nil, to: one)
    stream[9] = 1  // the header's version
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    var r = b.receiver(into: into)
    #expect(throws: TaisceError.unsupportedVersion(1)) { try b.receive(&r, stream, now: 3) }
  }

  /// A stream stops after changing a block; the next sends it unchanged
  /// from the first snapshot, so the receiver must have put it back.
  @Test func whatAStoppedStreamWroteIsPutBack() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 20_000), now: 2)
    try a.setAttribute(f, n("user:t"), .uint64(1), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    try a.write(f, offset: 4096, pattern(9, 4096), now: 3)
    try a.write(f, offset: 30_000, pattern(9, 100), now: 3)
    try a.setAttribute(f, n("user:t"), .uint64(2), now: 3)
    let two = try a.takeSnapshot(now: noon + 1)
    var r = b.receiver(into: into)
    try b.receive(&r, withoutEnd(try streamOf(&a, from: one, to: two)), now: 4)
    // Back to what it was, but for the time, then something else.
    try a.write(f, offset: 4096, Array(pattern(1, 20_000)[4096..<8192]), now: 5)
    try a.truncate(f, size: 20_000, now: 5)
    try a.setAttribute(f, n("user:t"), .uint64(1), now: 5)
    try a.write(f, offset: 12_288, n("three"), now: 5)
    let three = try a.takeSnapshot(now: noon + 2)
    try transfer(&a, from: one, to: three, &b, into: into)
    try expectSame(&a, three, root, &b, into)
    try b.check()
  }

  @Test func aStoppedWholeStreamLeavesNoDataBehindInAHole() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 20_000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    var r = b.receiver(into: into)
    try b.receive(&r, withoutEnd(try streamOf(&a, from: nil, to: one)), now: 3)
    try a.truncate(f, size: 0, now: 4)
    try a.write(f, offset: 16_384, n("end"), now: 4)
    let two = try a.takeSnapshot(now: noon + 1)
    try transfer(&a, from: nil, to: two, &b, into: into)
    try expectSame(&a, two, root, &b, into)
    try b.check()
  }

  /// A stream that stops while putting nodes in place (here: a directory
  /// of the receiver's where a file goes) finishes when sent again, and no
  /// other one is taken until it has.
  @Test func aStreamStoppedWhilePlacingFinishesWhenSentAgain() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, pattern(1, 9000), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    try a.write(f, offset: 100, n("changed"), now: 3)
    _ = try a.create(root, n("g"), .file, mode: 0o644, now: 3)
    let two = try a.takeSnapshot(now: noon + 1)
    let mine = try b.create(into, n("g"), .directory, mode: 0o755, now: 4)
    _ = try b.create(mine, n("x"), .file, mode: 0o644, now: 4)
    let stream = try streamOf(&a, from: one, to: two)
    var r = b.receiver(into: into)
    #expect(throws: TaisceError.self) { try b.receive(&r, stream, now: 5) }
    try b.unlink(mine, n("x"), now: 6)
    try b.rmdir(into, n("g"), now: 6)
    let three = try a.takeSnapshot(now: noon + 2)
    #expect(throws: TaisceError.diverged) { try transfer(&a, from: one, to: three, &b, into: into) }
    try transfer(&a, from: one, to: two, &b, into: into)
    try expectSame(&a, two, root, &b, into)
    try b.check()
  }

  @Test func changesMadeOnTheReceiverRefuseTheNextStream() throws {
    for change in 0..<4 {
      var a = try newFS()
      let d = try a.create(root, n("d"), .directory, mode: 0o755, now: 2)
      let f = try a.create(d, n("f"), .file, mode: 0o644, now: 2)
      try a.write(f, offset: 0, pattern(1, 9000), now: 2)
      let one = try a.takeSnapshot(now: noon)
      var b = try newFS()
      let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
      try transfer(&a, from: nil, to: one, &b, into: into)
      let there = try b.lookup(into, n("d"))
      let file = try b.lookup(there, n("f"))
      switch change {
      case 0: try b.write(file, offset: 0, n("mine"), now: 3)
      case 1: try b.setAttribute(file, n("user:mine"), .bool(true), now: 3)
      case 2: try b.rename(into, n("d"), root, n("taken"), now: 3)  // out of recv, with the file
      default:
        // The snapshot it's compared with is gone.
        for s in try b.snapshots() { try b.deleteSnapshot(s) }
      }
      try a.write(f, offset: 5000, n("theirs"), now: 4)
      let two = try a.takeSnapshot(now: noon + 1)
      #expect(throws: TaisceError.diverged, "change \(change)") { try transfer(&a, from: one, to: two, &b, into: into) }
    }
  }

  @Test func theSnapshotAReceiveComparesWithIsNotDeleted() throws {
    var a = try newFS()
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    let base = try #require(try b.snapshots().first)
    _ = try a.create(root, n("f"), .file, mode: 0o644, now: 3)
    let two = try a.takeSnapshot(now: noon + 1)
    let stream = try streamOf(&a, from: one, to: two)
    var r = b.receiver(into: into)
    try b.receive(&r, withoutEnd(stream), now: 4)
    #expect(throws: TaisceError.busy) { try b.deleteSnapshot(base) }
    try b.receive(&r, Array(stream.suffix(13)), now: 4)
    #expect(r.done && r.snapshot != nil)
    try b.deleteSnapshot(base)
    try expectSame(&a, two, root, &b, into)
  }

  @Test func aReceivedFileUnlinkedWhileOpenDoesNotStopTheNext() throws {
    var a = try newFS()
    let f = try a.create(root, n("f"), .file, mode: 0o644, now: 2)
    try a.write(f, offset: 0, n("x"), now: 2)
    let one = try a.takeSnapshot(now: noon)
    var b = try newFS()
    let into = try b.create(root, n("recv"), .directory, mode: 0o755, now: 2)
    try transfer(&a, from: nil, to: one, &b, into: into)
    let there = try b.lookup(into, n("f"))
    b.opened(there)
    try b.unlink(into, n("f"), now: 3)
    try a.unlink(root, n("f"), now: 4)
    let two = try a.takeSnapshot(now: noon + 1)
    try transfer(&a, from: one, to: two, &b, into: into)
    try b.closed(there)
    try b.check()
  }
}

@Suite struct TaisceInterfaceBounds {
  @Test func sizesPastTheLargestAreRefused() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    let most = FileSystem<MemoryDevice>.maxFileSize
    #expect(throws: TaisceError.tooLarge) { try fs.truncate(f, size: most + 1, now: 3) }
    #expect(throws: TaisceError.tooLarge) { try fs.write(f, offset: most - 1, n("ab"), now: 3) }
    #expect(throws: TaisceError.tooLarge) { try fs.wroteBehind(f, through: most + 1, now: 3) }
    // A file of the largest size, one block of it written, is sent by its
    // blocks, not by its size.
    try fs.truncate(f, size: most, now: 3)
    try fs.write(f, offset: most - 3, n("end"), now: 3)
    let one = try fs.takeSnapshot(now: noon)
    #expect(try streamOf(&fs, from: nil, to: one).count < 10_000)
    try fs.check()
  }

  @Test func aCommitCutsTheJournalToItsLastRecords() throws {
    var fs = try newFS()
    fs.journalKeep = 10
    fs.journalDrop = 8
    for i in 0..<20 { _ = try fs.create(root, n("f\(i)"), .file, mode: 0o644, now: 2) }
    try fs.sync()
    let next = fs.nextSeq  // 41: two records a file
    #expect(try fs.journal(after: 0).first?.seq == next - 10)
    #expect(try fs.journal(after: 0).map(\.seq) == Array((next - 10)..<next))
    // All of it asked for: the newest stays.
    try fs.trimJournal(through: .max)
    #expect(try fs.journal(after: 0).map(\.seq) == [next - 1])
  }

  /// A volume whose journal is longer than a commit keeps (one filled
  /// faster than its commits drop): opened, synced and closed, it is byte
  /// for byte what it was; a commit with a change drops its part and no more.
  @Test func aLongJournalAloneIsNothingToWrite() throws {
    var fs = try newFS()
    let f = try fs.create(root, n("f"), .file, mode: 0o644, now: 2)
    let keep = fs.journalKeep, drop = UInt64(fs.journalDrop)
    fs.journalKeep = .max  // none dropped while it is filled
    // The records alone, not as many changes: past what is kept by three commits' worth.
    while fs.nextSeq <= keep + 3 * drop {
      var c = Changes()
      for _ in 0..<1024 { fs.journalData(&c, f, root) }
      try fs.applyChanges(c)
    }
    for _ in 0..<4 { try fs.sync() }
    let before = fs.engine.store.volume.device.storage
    var copy = MemoryDevice(blocks: UInt64(before.count / 4096))
    copy.storage = before
    var again = try FileSystem.mount(copy)
    #expect(again.journalKeep == keep)
    for _ in 0..<3 { try again.sync() }
    #expect(again.engine.store.volume.device.storage == before)
    let first = try #require(try again.journal(after: 0, limit: 1).first).seq
    #expect(first == 1)
    _ = try again.create(root, n("g"), .file, mode: 0o644, now: 3)
    // The change's own commit, then those that only give its blocks back.
    for _ in 0..<4 { try again.sync() }
    #expect(try again.journal(after: 0, limit: 1).first?.seq == first + drop)
    try again.check()
  }

  /// Groups that each add several times `journalDrop`: a journal as long
  /// as it may be grows by none of them, and one longer (a backlog) stays
  /// as long as it was, until small commits work it off.
  @Test func aLoadDoesNotOutrunTheJournalsCut() throws {
    var fs = try newFS()
    fs.journalDrop = 8
    var made = 0
    func load(_ fs: inout FileSystem<MemoryDevice>, _ files: Int) throws {
      for _ in 0..<files {
        _ = try fs.create(root, n("f\(made)"), .file, mode: 0o644, now: 2)
        made += 1
      }
      try fs.sync()
    }
    func length(_ fs: inout FileSystem<MemoryDevice>) throws -> Int { try fs.journal(after: 0).count }
    fs.journalKeep = .max
    try load(&fs, 100)
    fs.journalKeep = 50
    var before = try length(&fs)
    #expect(before == 200)
    for files in [30, 60, 5, 30] {  // the third adds 10 records, just over 8
      try load(&fs, files)
      #expect(try length(&fs) == before)
    }
    for _ in 0..<3 {  // two records in, eight out
      try load(&fs, 1)
      #expect(try length(&fs) == before - 6)
      before -= 6
    }
    // A mount knows nothing of the groups before it.
    var again = try FileSystem.mount(fs.engine.store.volume.device)
    (again.journalKeep, again.journalDrop) = (50, 8)
    try load(&again, 1)
    #expect(try length(&again) == before - 6)
    while try length(&again) > 50 { try load(&again, 1) }
    for _ in 0..<3 {
      try load(&again, 40)
      #expect(try length(&again) == 50)
    }
    try again.check()
  }

  @Test func aLongQueryNotDeepIsTaken() throws {
    var fs = try newFS()
    let text = [String](repeating: "!(size > 1)", count: 500).joined(separator: " && ")
    #expect(try fs.query(n(text), scan: true) == [root])
  }
}
