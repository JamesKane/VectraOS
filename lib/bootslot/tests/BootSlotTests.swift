// SPDX-License-Identifier: BSD-3-Clause

// The slot record (D204): its bytes, the loader's decision at each start, and
// what an update, a commit and a rollback do to it. Every sequence is played
// as the loader and the running system would play it, one boot after another.

import BootSlot
import Testing

private typealias R = BootSlot.Record

private func rec(
  _ active: BootSlot.Slot, good: BootSlot.Slot, booted: BootSlot.Slot, _ state: BootSlot.State, tries: UInt8 = 0, spare: Bool = false
) -> R {
  R(active: active, good: good, booted: booted, state: state, tries: tries, spare: spare)
}

private func bytes(_ r: R) -> [UInt8] {
  let raw = r.encode()
  return (0..<R.size).map { raw[$0] }
}

private func decode(_ b: [UInt8]) -> R? { R.decode(b.span.bytes) }

/// Both slots hold a system.
private func both(_: BootSlot.Slot) -> Bool { true }

/// The loader at one start: the record it leaves, the slot it starts and what it says. A record the loader
/// writes is read back from its bytes, as the next start reads it.
private func start(_ r: R?, present: (BootSlot.Slot) -> Bool = both) -> (slot: BootSlot.Slot, record: R?, event: BootSlot.Event) {
  let boot = BootSlot.decide(r, present: present)
  let after = boot.write.map { decode(bytes($0)) } ?? r
  return (boot.slot, after, boot.event)
}

@Suite("BootSlot record")
struct RecordTests {
  @Test func roundTrips() {
    for active in [BootSlot.Slot.a, .b] {
      for state in [BootSlot.State.committed, .trial, .failed] {
        for spare in [false, true] {
          let r = rec(active, good: active.other, booted: active, state, tries: 3, spare: spare)
          #expect(decode(bytes(r)) == r)
        }
      }
    }
  }

  @Test func isSixteenBytesWithMagicAndVersion() {
    let b = bytes(rec(.b, good: .a, booted: .a, .trial, tries: 2))
    #expect(b.count == 16)
    #expect(Array(b[0..<4]) == Array("VXSL".utf8))
    #expect(b[4] == 1)
    #expect(Array(b[5...10]) == [1, 0, 0, 1, 2, 0])
  }

  @Test func theChecksumIsCrc32OfTheFirstTwelveBytes() {
    // CRC-32 (IEEE) of "VXSL\x01\x01\x00\x00\x01\x02\x00\x00", computed by the standard algorithm.
    let b = bytes(rec(.b, good: .a, booted: .a, .trial, tries: 2))
    var crc: UInt32 = 0xFFFF_FFFF
    for x in b[0..<12] {
      crc ^= UInt32(x)
      for _ in 0..<8 { crc = crc & 1 != 0 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
    }
    let want = ~crc
    #expect(UInt32(b[12]) | UInt32(b[13]) << 8 | UInt32(b[14]) << 16 | UInt32(b[15]) << 24 == want)
  }

  @Test func aFlippedBitIsNoRecord() {
    let good = bytes(rec(.b, good: .a, booted: .a, .trial, tries: 2))
    for i in 0..<16 {
      for bit in 0..<8 {
        var b = good
        b[i] ^= 1 << UInt8(bit)
        #expect(decode(b) == nil, "byte \(i) bit \(bit)")
      }
    }
  }

  @Test func aShortOrFutureOrOutOfRangeRecordIsNoRecord() {
    let good = bytes(rec(.a, good: .a, booted: .a, .committed))
    #expect(decode(Array(good[0..<15])) == nil)
    #expect(decode([]) == nil)
    #expect(decode(good + [0, 0, 0, 0]) != nil, "a longer file: the record is the first 16 bytes")
    // A version the loader doesn't know, with a good checksum, is not read.
    var future = good
    future[4] = 2
    #expect(decode(future) == nil)
  }
}

@Suite("BootSlot the loader's decision")
struct DecideTests {
  @Test func noRecordStartsSlotAAndWritesNothing() {
    let boot = BootSlot.decide(nil, present: both)
    #expect(boot.slot == .a)
    #expect(boot.write == nil)
    #expect(boot.event == .noRecord)
  }

  @Test func aCommittedSystemStartsAgainAndWritesNothingMore() {
    let r = rec(.b, good: .b, booted: .b, .committed, spare: true)
    let boot = BootSlot.decide(r, present: both)
    #expect(boot.slot == .b)
    #expect(boot.write == nil)
    #expect(boot.event == .steady)
  }

  @Test func theFirstStartAfterASwitchRecordsTheSlotThatRuns() {
    let r = rec(.a, good: .a, booted: .b, .committed, spare: true)
    let boot = BootSlot.decide(r, present: both)
    #expect(boot.slot == .a)
    #expect(boot.write == rec(.a, good: .a, booted: .a, .committed, spare: true))
  }

  @Test func aTrialIsCountedBeforeItStarts() {
    let r = rec(.b, good: .a, booted: .a, .trial, tries: 2)
    let boot = BootSlot.decide(r, present: both)
    #expect(boot.slot == .b)
    #expect(boot.event == .trial(triesLeft: 1))
    #expect(boot.write == rec(.b, good: .a, booted: .b, .trial, tries: 1))
  }

  @Test func aTrialOutOfTriesFallsBackToTheGoodSlot() {
    let r = rec(.b, good: .a, booted: .b, .trial, tries: 0)
    let boot = BootSlot.decide(r, present: both)
    #expect(boot.slot == .a)
    #expect(boot.event == .outOfTries)
    #expect(boot.write == rec(.a, good: .a, booted: .a, .failed))
  }

  @Test func aTrialWhoseFilesAreGoneFallsBackAtOnce() {
    let r = rec(.b, good: .a, booted: .a, .trial, tries: 3)
    let boot = BootSlot.decide(r, present: { $0 == .a })
    #expect(boot.slot == .a)
    #expect(boot.event == .missing)
    #expect(boot.write?.state == .failed)
    #expect(boot.write?.tries == 0)
  }

  @Test func aFailedStateStartsTheGoodSlotWithoutAnotherWrite() {
    let r = rec(.a, good: .a, booted: .a, .failed)
    let boot = BootSlot.decide(r, present: both)
    #expect(boot.slot == .a)
    #expect(boot.write == nil)
  }

  @Test func aTrialThatNeverComesUpIsStartedExactlyItsTries() {
    for tries in 1...BootSlot.maxTries {
      var r: R? = rec(.b, good: .a, booted: .a, .trial, tries: tries)
      var starts = 0
      var last = start(r)
      while last.slot == .b {
        starts += 1
        r = last.record
        last = start(r)
        precondition(starts <= 10)
      }
      #expect(starts == Int(tries))
      #expect(last.slot == .a)
      #expect(last.record == rec(.a, good: .a, booted: .a, .failed))
      // And it stays there.
      #expect(start(last.record).slot == .a)
    }
  }
}

@Suite("BootSlot what the running system does")
struct RunningTests {
  /// An update from the system that runs in `booted`: the records it writes, then the loader's start.
  private func update(_ r: R, tries: UInt8 = 2) -> R? {
    guard case .success = BootSlot.inactive(r), case .success(let staged) = BootSlot.stage(r, tries: tries) else { return nil }
    return staged
  }

  @Test func theFirstUpdateOfAnEspWithoutSlotsWritesSlotB() {
    guard case .success(let slot) = BootSlot.inactive(BootSlot.single) else { Issue.record("refused"); return }
    #expect(slot == .b)
    guard case .success(let staged) = BootSlot.stage(BootSlot.single, tries: 3) else { Issue.record("refused"); return }
    #expect(staged == rec(.b, good: .a, booted: .a, .trial, tries: 3))
  }

  @Test func theRecordWhileTheSlotIsWrittenCantBeGoneBackTo() {
    let r = rec(.a, good: .a, booted: .a, .committed, spare: true)
    #expect(BootSlot.writing(r) == rec(.a, good: .a, booted: .a, .committed, spare: false))
    if case .failure(let why) = BootSlot.rollback(BootSlot.writing(r)) { #expect(why == .noSpare) } else { Issue.record("rolled back into a half-written slot") }
  }

  @Test func aGoodBootCommitsAndKeepsTheOldSystemAsTheSpare() {
    var r: R? = BootSlot.single
    guard case .success(let staged) = BootSlot.stage(r!, tries: 2) else { Issue.record("refused"); return }
    r = staged
    let boot = start(r)
    #expect(boot.slot == .b)
    guard case .success(let committed) = BootSlot.commit(boot.record) else { Issue.record("refused"); return }
    #expect(committed == rec(.b, good: .b, booted: .b, .committed, spare: true))
    #expect(start(committed).slot == .b)
    #expect(start(committed).record == committed)
  }

  @Test func theNextUpdateWritesTheOtherSlot() {
    let r = rec(.b, good: .b, booted: .b, .committed, spare: true)
    guard case .success(let slot) = BootSlot.inactive(r) else { Issue.record("refused"); return }
    #expect(slot == .a)
    #expect(update(r) == rec(.a, good: .b, booted: .b, .trial, tries: 2))
  }

  @Test func anUncommittedTrialMayNotBeUpdatedOver() {
    // The running system is the trial; the other slot holds the good one.
    let r = rec(.b, good: .a, booted: .b, .trial, tries: 1)
    #expect(BootSlot.inactive(r) == .failure(.trialRunning))
    #expect(BootSlot.stage(r, tries: 2) == .failure(.trialRunning))
  }

  @Test func aStagedTrialNotYetStartedMayBeStagedAgain() {
    // Staged from a, not rebooted: the running system is a, the good one; the trial's slot is free to write.
    let r = rec(.b, good: .a, booted: .a, .trial, tries: 2)
    #expect(BootSlot.inactive(r) == .success(.b))
    #expect(BootSlot.stage(r, tries: 5) == .success(rec(.b, good: .a, booted: .a, .trial, tries: 5)))
  }

  @Test func triesAreOneToNine() {
    #expect(BootSlot.stage(BootSlot.single, tries: 0) == .failure(.badTries))
    #expect(BootSlot.stage(BootSlot.single, tries: 10) == .failure(.badTries))
    #expect(BootSlot.stage(BootSlot.single, tries: 9) != .failure(.badTries))
  }

  @Test func commitNeedsARunningTrial() {
    #expect(BootSlot.commit(nil) == .failure(.noRecord))
    #expect(BootSlot.commit(rec(.a, good: .a, booted: .a, .committed)) == .failure(.notTrial))
    #expect(BootSlot.commit(rec(.a, good: .a, booted: .a, .failed)) == .failure(.notTrial))
    // Staged and not started: the running system isn't the trial, and mustn't vouch for it.
    #expect(BootSlot.commit(rec(.b, good: .a, booted: .a, .trial, tries: 2)) == .failure(.notRunning))
  }

  @Test func aRollbackOfAStagedTrialCancelsIt() {
    let r = rec(.b, good: .a, booted: .a, .trial, tries: 2)
    guard case .success(let rolled) = BootSlot.rollback(r) else { Issue.record("refused"); return }
    #expect(rolled.rolled == .cancelled)
    #expect(rolled.record == rec(.a, good: .a, booted: .a, .committed))
    #expect(start(rolled.record).slot == .a)
  }

  @Test func aRollbackOfARunningTrialGivesItUp() {
    let r = rec(.b, good: .a, booted: .b, .trial, tries: 1)
    guard case .success(let rolled) = BootSlot.rollback(r) else { Issue.record("refused"); return }
    #expect(rolled.rolled == .abandoned)
    #expect(rolled.record == rec(.a, good: .a, booted: .b, .failed))
    #expect(start(rolled.record).slot == .a)
    #expect(start(rolled.record).record == rec(.a, good: .a, booted: .a, .failed))
  }

  @Test func aRollbackOfACommittedSystemSwitchesToTheSpareAndBack() {
    let r = rec(.b, good: .b, booted: .b, .committed, spare: true)
    guard case .success(let first) = BootSlot.rollback(r) else { Issue.record("refused"); return }
    #expect(first.rolled == .switched)
    #expect(first.record == rec(.a, good: .a, booted: .b, .committed, spare: true))
    let boot = start(first.record)
    #expect(boot.slot == .a)
    #expect(boot.record == rec(.a, good: .a, booted: .a, .committed, spare: true))
    // The system it replaced is now the spare: the way back goes both ways.
    guard case .success(let second) = BootSlot.rollback(boot.record) else { Issue.record("refused"); return }
    #expect(second.record.active == .b)
  }

  @Test func thereIsNothingToGoBackToWithoutASpare() {
    #expect(BootSlot.rollback(nil) == .failure(.noRecord))
    #expect(BootSlot.rollback(rec(.a, good: .a, booted: .a, .committed)) == .failure(.noSpare))
    // After a trial fell back, the slot of the failed trial is no system to return to.
    let fell = start(rec(.b, good: .a, booted: .b, .trial, tries: 0))
    #expect(BootSlot.rollback(fell.record) == .failure(.noSpare))
  }

  @Test func aWholeLife() {
    // Install (no record), update to b, commit; update to a, which never commits and falls back; roll back to a.
    var r: R? = nil
    var running = start(r)
    #expect(running.slot == .a)

    r = BootSlot.single
    guard case .success(let one) = BootSlot.stage(r!, tries: 2) else { Issue.record("refused"); return }
    r = one
    running = start(r)
    #expect(running.slot == .b)
    guard case .success(let two) = BootSlot.commit(running.record) else { Issue.record("refused"); return }
    r = two
    running = start(r)
    #expect(running.slot == .b)

    guard case .success(let three) = BootSlot.stage(r!, tries: 1) else { Issue.record("refused"); return }
    r = three
    running = start(r)
    #expect(running.slot == .a, "the trial in a")
    #expect(BootSlot.inactive(running.record!) == .failure(.trialRunning))
    r = running.record  // never committed
    running = start(r)
    #expect(running.slot == .b, "out of tries: back to b")
    #expect(running.record == rec(.b, good: .b, booted: .b, .failed))
    #expect(BootSlot.rollback(running.record) == .failure(.noSpare))
    // The next update writes a again.
    #expect(BootSlot.inactive(running.record!) == .success(.a))
  }
}
