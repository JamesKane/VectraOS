// SPDX-License-Identifier: BSD-3-Clause

// What Radharc's drawing thread is asked to draw (windows' frames, clocks' faces), and in which theme. A theme's change
// drops what waits, and what was being drawn is no longer wanted: it is in the theme before. Its owner locks it.

/// The jobs asked, first come first drawn, and the theme they are for, as a number that a change of theme raises.
public struct DrawJobs<Job> {
  var waiting: [Job] = []
  public private(set) var generation = 0

  public init() {}

  public var isEmpty: Bool { waiting.isEmpty }

  public mutating func ask(_ job: Job) { waiting.append(job) }

  /// The next to draw, and the generation it is drawn for: `wants` is asked with it when it is done.
  public mutating func next() -> (generation: Int, job: Job)? {
    waiting.isEmpty ? nil : (generation, waiting.removeFirst())
  }

  /// Another theme is in force.
  public mutating func themeChanged() {
    generation += 1
    waiting = []
  }

  /// Whether what was drawn for `generation` is in the theme in force. Asked under the lock a theme is put in force
  /// under, and what was drawn is kept before that lock is let go: a change between the two would leave the old theme's.
  public func wants(_ generation: Int) -> Bool { self.generation == generation }
}
