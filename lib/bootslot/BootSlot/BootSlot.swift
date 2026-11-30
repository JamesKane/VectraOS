// SPDX-License-Identifier: BSD-3-Clause

// The ESP's slot record (D204): which of the two copies of the system the
// loader starts, whether that copy is on trial, and the last one known to be
// good. Pure: bytes in, bytes and decisions out, no allocation (the loader has
// no heap) and no firmware. The loader (boot/Loader/Slots.swift) reads
// `\croi\slot`, asks `decide`, writes what it says and starts the slot;
// bin/update and the launcher change the record through `stage`, `commit` and
// `rollback`, with the ESP in the esp service's tree (update(8)). Each of them
// includes this file; the host tests (BootSlotTests) give it records.
//
// Slot A is the installer's layout, `\croi\kernel.elf`, `bootfs.img` and
// `cmdline`; slot B is the same three names in `\croi\b\`. An ESP with no
// record, which is every ESP the installer made before slots, starts slot A as
// it always did.

/// The slot record and what is done with it.
public enum BootSlot {
  /// One of the two copies of kernel, bootfs and command line.
  public enum Slot: UInt8, Equatable, Sendable {
    case a = 0
    case b = 1

    /// The other slot.
    public var other: Slot { self == .a ? .b : .a }
    /// The slot's letter, for messages and `update`'s arguments.
    public var name: StaticString { self == .a ? "a" : "b" }
  }

  /// Where the system stands.
  public enum State: UInt8, Equatable, Sendable {
    /// `active` is the system last known to be good (`good == active`).
    case committed = 0
    /// `active` is a new system on trial: started up to `tries` more times, until it is committed.
    case trial = 1
    /// The last trial ran out of tries or couldn't be read, and `active` is the good slot again.
    case failed = 2

    public var name: StaticString {
      switch self {
      case .committed: "committed"
      case .trial: "trial"
      case .failed: "failed"
      }
    }
  }

  /// The record: 16 bytes, which a loader writes over the old in one sector.
  public struct Record: Equatable, Sendable {
    /// The slot the loader starts.
    public var active: Slot
    /// The last slot committed.
    public var good: Slot
    /// The slot the loader started last: the one that is running.
    public var booted: Slot
    public var state: State
    /// Starts the trial has left (`state == .trial`).
    public var tries: UInt8
    /// The slot that isn't `good` holds the system `good` replaced, complete: a rollback may start it.
    public var spare: Bool

    public init(active: Slot, good: Slot, booted: Slot, state: State, tries: UInt8, spare: Bool) {
      self.active = active
      self.good = good
      self.booted = booted
      self.state = state
      self.tries = tries
      self.spare = spare
    }

    public static let size = 16
    static let version: UInt8 = 1

    /// The record in a file's bytes (the file may be longer): nil if the magic, version, a field
    /// or the checksum is wrong, which the loader treats as no record.
    public static func decode(_ bytes: RawSpan) -> Record? {
      guard bytes.byteCount >= size else { return nil }
      var raw = InlineArray<16, UInt8>(repeating: 0)
      for i in 0..<size { raw[i] = unsafe bytes.unsafeLoad(fromByteOffset: i, as: UInt8.self) }
      guard raw[0] == 0x56, raw[1] == 0x58, raw[2] == 0x53, raw[3] == 0x4C, raw[4] == version else { return nil }  // "VXSL"
      let stored = UInt32(raw[12]) | UInt32(raw[13]) << 8 | UInt32(raw[14]) << 16 | UInt32(raw[15]) << 24
      guard stored == BootSlot.checksum(raw) else { return nil }
      guard let active = Slot(rawValue: raw[5]), let good = Slot(rawValue: raw[6]), let booted = Slot(rawValue: raw[7]),
        let state = State(rawValue: raw[8]), raw[10] <= 1, raw[11] == 0
      else { return nil }
      return Record(active: active, good: good, booted: booted, state: state, tries: raw[9], spare: raw[10] == 1)
    }

    /// The record's file bytes.
    public func encode() -> InlineArray<16, UInt8> {
      var raw = InlineArray<16, UInt8>(repeating: 0)
      raw[0] = 0x56
      raw[1] = 0x58
      raw[2] = 0x53
      raw[3] = 0x4C
      raw[4] = Self.version
      raw[5] = active.rawValue
      raw[6] = good.rawValue
      raw[7] = booted.rawValue
      raw[8] = state.rawValue
      raw[9] = tries
      raw[10] = spare ? 1 : 0
      let sum = BootSlot.checksum(raw)
      raw[12] = UInt8(truncatingIfNeeded: sum)
      raw[13] = UInt8(truncatingIfNeeded: sum >> 8)
      raw[14] = UInt8(truncatingIfNeeded: sum >> 16)
      raw[15] = UInt8(truncatingIfNeeded: sum >> 24)
      return raw
    }
  }

  /// CRC-32 (IEEE, reflected) of the first 12 bytes of a record.
  static func checksum(_ raw: InlineArray<16, UInt8>) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for i in 0..<12 {
      crc ^= UInt32(raw[i])
      for _ in 0..<8 { crc = crc & 1 != 0 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
    }
    return ~crc
  }

  // MARK: The loader's decision

  /// What the loader did, for its console line.
  public enum Event: Equatable, Sendable {
    /// No record (or none the loader can read): slot A, as an ESP without slots.
    case noRecord
    /// The committed or failed system, started again.
    case steady
    /// A trial started, with `triesLeft` after this start.
    case trial(triesLeft: UInt8)
    /// The trial was out of tries: the good slot starts.
    case outOfTries
    /// The trial's files aren't on the volume: the good slot starts.
    case missing
  }

  /// The slot to start, and the record to write before starting it (nil: as it is).
  public struct Boot: Equatable, Sendable {
    public var slot: Slot
    public var write: Record?
    public var event: Event
  }

  /// Which slot the loader starts and what it records first. `present` says whether a slot's
  /// kernel and bootfs are on the volume. A trial is counted before it starts, so that a trial
  /// that never comes up (a hang, a panic, a reset) is started only `tries` times.
  public static func decide(_ record: Record?, present: (Slot) -> Bool) -> Boot {
    guard var r = record else { return Boot(slot: .a, write: nil, event: .noRecord) }
    switch r.state {
    case .committed, .failed:
      return Boot(slot: r.active, write: noting(&r), event: .steady)
    case .trial:
      guard r.tries > 0 else { return fallBack(r, .outOfTries) }
      guard present(r.active) else { return fallBack(r, .missing) }
      r.tries -= 1
      r.booted = r.active
      return Boot(slot: r.active, write: r, event: .trial(triesLeft: r.tries))
    }
  }

  /// `booted` brought up to `active`, if it isn't: the record to write, or nil.
  private static func noting(_ r: inout Record) -> Record? {
    guard r.booted != r.active else { return nil }
    r.booted = r.active
    return r
  }

  private static func fallBack(_ r: Record, _ why: Event) -> Boot {
    let back = Record(active: r.good, good: r.good, booted: r.good, state: .failed, tries: 0, spare: false)
    return Boot(slot: r.good, write: back, event: why)
  }

  // MARK: What the running system does

  /// Why a change to the record is refused.
  public enum Refusal: Error, Equatable, Sendable {
    /// The ESP has no record: it holds one system.
    case noRecord
    /// The running system is a trial that isn't committed: its good slot is the other one, which
    /// an update would overwrite.
    case trialRunning
    /// There is no trial to commit.
    case notTrial
    /// The trial is staged and not started: the running system isn't it.
    case notRunning
    /// There is no earlier system to go back to.
    case noSpare
    /// A trial's tries are 1 to 9.
    case badTries
  }

  public static let maxTries: UInt8 = 9

  /// The record a first update starts from: the ESP holds one system, in slot A.
  public static let single = Record(active: .a, good: .a, booted: .a, state: .committed, tries: 0, spare: false)

  /// The slot an update writes: the one that isn't running. Refused while the running system is a
  /// trial that isn't committed, since the other slot then holds the only good system.
  public static func inactive(_ r: Record) -> Result<Slot, Refusal> {
    r.booted == r.good ? .success(r.booted.other) : .failure(.trialRunning)
  }

  /// The record while the inactive slot is written: it can't be gone back to until it's complete.
  public static func writing(_ r: Record) -> Record {
    var w = r
    w.spare = false
    return w
  }

  /// The record once the inactive slot is written and read back: it starts next boot, on trial.
  public static func stage(_ r: Record, tries: UInt8) -> Result<Record, Refusal> {
    guard tries >= 1, tries <= maxTries else { return .failure(.badTries) }
    switch inactive(r) {
    case .failure(let why): return .failure(why)
    case .success(let slot):
      return .success(Record(active: slot, good: r.good, booted: r.booted, state: .trial, tries: tries, spare: false))
    }
  }

  /// The running trial declared good: it becomes the good slot, and the one it replaced the spare.
  public static func commit(_ r: Record?) -> Result<Record, Refusal> {
    guard let r else { return .failure(.noRecord) }
    guard r.state == .trial else { return .failure(.notTrial) }
    guard r.booted == r.active else { return .failure(.notRunning) }
    return .success(Record(active: r.active, good: r.active, booted: r.booted, state: .committed, tries: 0, spare: true))
  }

  /// What a rollback did.
  public enum Rolled: Equatable, Sendable {
    /// A trial staged and not started, cancelled.
    case cancelled
    /// The trial running, given up: the good slot starts next boot.
    case abandoned
    /// The spare is the system from the next boot.
    case switched
  }

  /// The record after a rollback, and what it did.
  public struct Rollback: Equatable, Sendable {
    public var record: Record
    public var rolled: Rolled
  }

  /// A way back: cancels a staged trial, gives up a running one, or switches to the spare.
  public static func rollback(_ record: Record?) -> Result<Rollback, Refusal> {
    guard let r = record else { return .failure(.noRecord) }
    if r.state == .trial {
      let running = r.booted == r.active
      let back = Record(active: r.good, good: r.good, booted: r.booted, state: running ? .failed : .committed, tries: 0, spare: false)
      return .success(Rollback(record: back, rolled: running ? .abandoned : .cancelled))
    }
    guard r.spare else { return .failure(.noSpare) }
    let spare = r.active.other
    return .success(Rollback(record: Record(active: spare, good: spare, booted: r.booted, state: .committed, tries: 0, spare: true), rolled: .switched))
  }
}
