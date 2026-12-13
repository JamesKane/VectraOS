// SPDX-License-Identifier: BSD-3-Clause

// How long Radharc waits before it opens an input device's or the display driver's stream again, after it ended: a
// service that restarts (kbdfs, mouse, the display driver) is followed, and one that is gone is not hammered.

public struct Backoff: Sendable {
  public let first: Int64
  public let limit: Int64
  var current: Int64

  public init(first: Int64 = 100_000_000, limit: Int64 = 5_000_000_000) {
    self.first = first
    self.limit = limit
    current = first
  }

  /// The wait before the next try (ns), doubling up to the limit.
  public mutating func next() -> Int64 {
    defer { current = Swift.min(current * 2, limit) }
    return current
  }

  /// The stream gave something: the next wait is the first again.
  public mutating func reset() { current = first }
}
