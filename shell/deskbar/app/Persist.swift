// SPDX-License-Identifier: BSD-3-Clause

// How a thread of Deskbar's that waits in one read for good goes on when the machine has no room for it for a while.

/// How a turn of such a thread ended.
public enum Turn: Sendable {
  /// What it waited for came: the next turn is at once.
  case done
  /// It failed for now, the machine having run out of something: the next turn is after a pause.
  case failed
  /// What it reads is gone, or never was: there is no next turn.
  case over
}

/// Runs `turn` again and again until it is over, with a `pause` after each that failed.
public func persist(pause: () -> Void, _ turn: () -> Turn) {
  while true {
    switch turn() {
    case .done: continue
    case .failed: pause()
    case .over: return
    }
  }
}
