// SPDX-License-Identifier: BSD-3-Clause

// The Settings writes Radharc has asked of its desk worker and the worker hasn't finished: the one way to say a write
// is pending. What is read from an area while a write to it is pending is stale, and the write's own watch event
// settles it again, so a settle skips; a settle that read before a write began or ended (the generation moved) skips
// too, for it read something older than the write.

/// Writes counted by area, from the moment one is asked until the worker has stored it. Under the state's lock.
public struct PendingWrites {
  var areas: [String] = []
  /// Moves whenever a write is asked or finished.
  public private(set) var generation = 0

  public init() {}

  /// A write to `area` is asked.
  public mutating func asked(_ area: String) {
    areas.append(area)
    generation &+= 1
  }

  /// The worker has stored one write to `area` (or failed to).
  public mutating func finished(_ area: String) {
    if let i = areas.firstIndex(where: { $0.utf8.elementsEqual(area.utf8) }) { areas.remove(at: i) }
    generation &+= 1
  }

  /// Whether a write to any of `named` is asked and not finished.
  public func holds(_ named: [String]) -> Bool {
    areas.contains { a in named.contains { $0.utf8.elementsEqual(a.utf8) } }
  }

  /// Whether what was read at `generation` of `named` areas may be applied: nothing is pending, and nothing moved
  /// since the read began.
  public func allows(readAt generation: Int, of named: [String]) -> Bool {
    self.generation == generation && !holds(named)
  }
}
