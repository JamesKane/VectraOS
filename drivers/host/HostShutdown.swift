// SPDX-License-Identifier: BSD-3-Clause

// What a driver host does before its device goes (D170, D173): a device that
// must be stopped while it still has power, or before memory is another
// system's (an MCU with a program of its own), adds a step, and the thread
// that waits for devmgr's notice (Notice.swift) runs the steps, answers and
// exits. A step is bounded by its own timeout, and asks nothing of devmgr's
// tree: devmgr goes on when its time is over, whatever the host does.

import Sys

public final class HostShutdown: @unchecked Sendable {
  /// The host's one list.
  public static let shared = HostShutdown()

  let lock = Lock()
  var steps: [(name: String, body: @Sendable () -> Bool)] = []
  var ran = false
  var left = false

  public init() {}

  /// Adds a step. Steps run last added first (a driver adds the one that
  /// quiesces its device after the ones that depend on it).
  public func add(_ name: String, _ body: @escaping @Sendable () -> Void) {
    addStop(name) { body(); return true }
  }

  /// Adds a step that knows whether it stopped the device: where it didn't,
  /// devmgr isn't told that it has.
  public func addStop(_ name: String, _ body: @escaping @Sendable () -> Bool) {
    lock.withLock { steps.append((name, body)) }
  }

  /// Whether a step that ran left the device running.
  public var failed: Bool { lock.withLock { left } }

  /// The names of the steps added, in the order they will run.
  public var names: [String] { lock.withLock { steps.reversed().map { $0.name } } }

  /// Runs every step once, the last added first, and returns their names in
  /// the order they ran. A second call runs nothing and returns none: a step
  /// that started the end itself and the thread that waits for it are one
  /// end.
  @discardableResult
  public func run() -> [String] {
    let todo: [(name: String, body: @Sendable () -> Bool)] = lock.withLock {
      if ran { return [] }
      ran = true
      return steps.reversed()
    }
    for step in todo where !step.body() { lock.withLock { left = true } }
    return todo.map { $0.name }
  }
}
