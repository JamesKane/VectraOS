// SPDX-License-Identifier: BSD-3-Clause

// What bounds crash records (D191, crash(6)). A crash that repeats must
// not fill the disk, hold every process in the system or wake the user
// every second, so each of these has a number:
//   - a record is kept for each cause, not each crash: the same program
//     and fault at the same place in the same object within `mergeSeconds` of the last
//     such record only adds to its `Crash:Count`;
//   - at most `maxHeld` processes are held at once, each for at most
//     `holdSeconds`; a crash past that is recorded and released at once;
//   - at most `maxRecords` records and `maxBytes` bytes are kept, the
//     oldest going first;
//   - a notice is posted for a new record, never for a merged one.

public struct CrashPolicy: Equatable, Sendable {
  public var holdSeconds: Int64 = 30
  public var maxHeld = 4
  public var maxRecords = 32
  public var maxBytes = 4 << 20
  public var mergeSeconds: Int64 = 10

  public init() {}
}

/// What makes two crashes the same.
public struct CrashCause: Equatable, Sendable {
  public var program: String
  public var exception: String
  public var pc: UInt64
  public init(program: String, exception: String, pc: UInt64) {
    (self.program, self.exception, self.pc) = (program, exception, pc)
  }

  // Bytewise: String's == needs Unicode tables, which programs on the device don't carry.
  public static func == (a: CrashCause, b: CrashCause) -> Bool {
    a.pc == b.pc && a.program.utf8.elementsEqual(b.program.utf8) && a.exception.utf8.elementsEqual(b.exception.utf8)
  }
}

/// The records crashd keeps, as it knows them: by number, newest last.
public struct CrashBook: Sendable {
  public struct Entry: Equatable, Sendable {
    public var number: Int
    public var cause: CrashCause?
    public var time: Int64
    public var size: Int
    public var count: Int
    public init(number: Int, cause: CrashCause?, time: Int64, size: Int, count: Int = 1) {
      (self.number, self.cause, self.time, self.size, self.count) = (number, cause, time, size, count)
    }
  }

  public enum Decision: Equatable, Sendable {
    /// The same cause as record `number`, which now counts `count`.
    case merge(number: Int, count: Int)
    /// A new record, `number`; these are the numbers to remove for room.
    case new(number: Int, evict: [Int])
  }

  public var policy: CrashPolicy
  public private(set) var entries: [Entry] = []
  public private(set) var next = 1

  public init(policy: CrashPolicy = CrashPolicy(), existing: [Entry] = []) {
    self.policy = policy
    entries = existing.sorted { $0.number < $1.number }
    next = (entries.last?.number ?? 0) + 1
  }

  public var bytes: Int { entries.reduce(0) { $0 + $1.size } }

  /// What to do with a crash of `cause` at `time`, of about `size` bytes.
  /// `cause` is nil for a record that merges with nothing (a kernel panic).
  public mutating func note(_ cause: CrashCause?, time: Int64, size: Int) -> Decision {
    if let cause, let i = entries.lastIndex(where: { $0.cause == cause }),
       time - entries[i].time <= policy.mergeSeconds {
      entries[i].count += 1
      entries[i].time = time
      return .merge(number: entries[i].number, count: entries[i].count)
    }
    var evict: [Int] = []
    var kept = entries
    var total = bytes + size
    while !kept.isEmpty, kept.count + 1 > policy.maxRecords || total > policy.maxBytes {
      let old = kept.removeFirst()
      evict.append(old.number)
      total -= old.size
    }
    entries = kept
    let number = next
    next += 1
    entries.append(Entry(number: number, cause: cause, time: time, size: size))
    return .new(number: number, evict: evict)
  }

  /// A record's size once its file is written (the estimate was of the render).
  public mutating func resize(_ number: Int, to size: Int) {
    if let i = entries.firstIndex(where: { $0.number == number }) { entries[i].size = size }
  }

  /// Whether another process may be held, when `held` are.
  public func mayHold(_ held: Int) -> Bool { held < policy.maxHeld }
}
