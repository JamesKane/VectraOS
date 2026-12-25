// SPDX-License-Identifier: BSD-3-Clause

// Emptying the Trash, away from the windows' thread: the host runs it on
// one of its own with its own channel to the volume, and the Trash's window
// shows how far it is and can stop it. It goes on if that window is closed.

import Sys
import Tracker

public final class Erasure: Sendable {
  public struct State: Sendable {
    public var deleted = 0
    public var failed = 0
    /// Those of `watched` that were deleted.
    var gone: Set<UInt64> = []
    public var stopped = false
    public var ended = false
  }

  let items: [Doomed]
  /// The nodes Undo and Redo know.
  let watched: Set<UInt64>
  let state = Locked<State>(State())

  init(_ items: [Doomed], watched: Set<UInt64>) {
    self.items = items
    self.watched = watched
  }

  public var now: State { state.withLock { $0 } }

  /// Stops after the entry being deleted.
  public func stop() { state.withLock { $0.stopped = true } }

  /// Deletes them, on the calling thread; `wake` when there is something
  /// new to show. With no volume, none could be.
  public func run(_ volume: Volume?, wake: () -> Void) {
    var failed = items.count
    if let volume {
      failed = volume.erase(items) { node in
        let (n, goOn) = state.withLock { s -> (Int, Bool) in
          s.deleted += 1
          if watched.contains(node) { s.gone.insert(node) }
          return (s.deleted, !s.stopped)
        }
        if n % 256 == 0 { wake() }
        return goOn
      }
    }
    state.withLock {
      $0.failed = failed
      $0.ended = true
    }
    wake()
  }

  /// The Trash window's status line, while it goes on and after.
  var line: String {
    let s = now
    let n = s.deleted == 1 ? "1 item" : "\(s.deleted) items"
    if !s.ended { return s.stopped ? "Stopping…" : "Deleting: \(n) so far" }
    if s.failed > 0 { return "Deleted \(n); \(s.failed) couldn't be deleted" }
    return s.stopped ? "Stopped: \(n) deleted, the rest is still here" : "Deleted \(n)"
  }
}

/// The question before anything is deleted, always asked.
struct EraseQuestion {
  let items: [Doomed]
  let spec: AlertWords
}

/// Its words, apart from the kit so that they can be read in one place.
struct AlertWords: Equatable {
  var message: String
  var detail: String
  var answer: String

  /// `name`: the one entry's, if there is one; `selected`: these of the
  /// Trash, not all of it; `snapshots`: how many the volume holds.
  init(count: Int, name: String?, selected: Bool, snapshots: Int) {
    if let name {
      message = "Delete \"\(name)\"?"
    } else {
      message = selected ? "Delete the \(count) selected items?" : "Delete the \(count) items in the Trash?"
    }
    detail = count == 1 ? "It can't be brought back." : "They can't be brought back."
    if snapshots > 0 {
      detail += " What is also in a snapshot of this volume can still be read there, and its space isn't freed until the snapshot is deleted."
    }
    answer = selected ? "Delete" : "Empty Trash"
  }
}
