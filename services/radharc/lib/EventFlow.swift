// SPDX-License-Identifier: BSD-3-Clause

// How far behind the reader of a window's events (or of `shortcuts`' presses) is (D213). A channel holds what its
// reader hasn't taken, and a writer is killed past 3500 messages of it. The kernel says how many a reader hasn't taken
// (`Channel.pending`), and that is the truth: the writer counts what it writes, takes the kernel's count in place of its
// own when it has reached `limit` and when the reader says it has read (`heard`, every `report` events, which is only a
// wake-up: a reader that lies gains nothing), and stops at `limit` unread ones, keeping the latest of what is a state
// and sending it when the count has fallen.

/// The writer's side.
public struct EventFlow: Equatable, Sendable {
  /// The unreported events at which the writer stops.
  public static let limit: UInt32 = 256
  /// The events a reader reads before it says so; under `limit`, so one that reads is never left stopped.
  public static let report: UInt32 = 64

  /// Events written since the kernel's count was last taken, and that count: those the reader may not have taken.
  public private(set) var unheard: UInt32 = 0
  /// The reader said it has read: the count is to be taken again.
  public private(set) var told = false
  public var behind: Bool { unheard >= Self.limit }
  /// Whether the kernel's count is to be taken now: the writer has stopped, or the reader has said it read.
  public var needsCount: Bool { told || behind }

  public init() {}

  /// Whether `events` more would pass the limit: a writer with that many held for one write keeps only the latest of each state.
  public func passes(with events: Int) -> Bool { events > Int(Self.limit) - Int(Swift.min(unheard, Self.limit)) }

  /// An event is about to be written (counted before the write: the report of it must not come first).
  public mutating func sent() { unheard &+= 1 }

  /// The reader's `heard`: a reason to take the kernel's count, no more.
  public mutating func heard(_ events: UInt32) { told = true }

  /// The kernel's count of what the reader hasn't taken, of this end's writes (`Channel.pending`).
  public mutating func counted(_ pending: Int) {
    unheard = UInt32(clamping: Swift.max(0, pending))
    told = false
  }
}

/// The reader's side.
public struct EventReader: Sendable {
  var unreported: UInt32 = 0

  public init() {}

  /// An event was read: the number to report with `heard`, when one is due.
  public mutating func read() -> UInt32? {
    unreported += 1
    guard unreported >= EventFlow.report else { return nil }
    defer { unreported = 0 }
    return unreported
  }
}
