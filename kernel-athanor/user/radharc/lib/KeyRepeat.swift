// SPDX-License-Identifier: BSD-3-Clause

// A held key's repeat (radharc(4)): the last key pressed, unless it is a
// modifier or a lock, repeats after `delay` and then every `interval`
// until it is released; pressing another key moves the repeat to that one,
// and releasing the repeating key ends it even if an earlier key is still
// down. Each repeat is the press again, flagged `isRepeat`, with the
// modifiers held now and the typed character it had.
//
// Pure: Radharc's repeat thread asks when the next repeat is due
// (`deadline`) and for the ones due by a time (`take`). With no key held
// there is no deadline, so nothing wakes: an idle desktop's thread sleeps
// until a key goes down.

public struct KeyRepeat: Sendable {
  /// The wait before the first repeat, and between the rest, in ns.
  public var delay: Int64
  public var interval: Int64
  /// The key repeating: its press, as the window got it.
  var key: InputEvent? = nil
  var next: Int64 = 0
  /// The window the repeating key went down in (0: none), set by whoever routes the press: its repeats go there
  /// or nowhere.
  public var window: UInt32 = 0

  /// Settings' `Keyboard:RepeatDelay` (ms) and `Keyboard:RepeatRate` (a
  /// second), kept within their ranges.
  public init(delayMs: Int = 500, rate: Int = 30) {
    delay = 0
    interval = 0
    set(delayMs: delayMs, rate: rate)
  }

  public mutating func set(delayMs: Int, rate: Int) {
    delay = Int64(Swift.min(Swift.max(delayMs, 150), 2000)) * 1_000_000
    interval = 1_000_000_000 / Int64(Swift.min(Swift.max(rate, 2), 60))
  }

  /// Whether a key repeats: not a modifier (usages 0xE0 to 0xE7), nor
  /// Caps, Num or Scroll Lock.
  public static func repeats(_ usage: UInt16) -> Bool {
    switch usage {
    case 0x39, 0x47, 0x53, 0xE0...0xE7, 0: return false
    default: return true
    }
  }

  /// A key event the window got, at `now`: a press starts (or moves) the
  /// repeat; a release of the repeating key ends it; the modifiers of any
  /// other event are noted for the repeats that follow. Whether the
  /// deadline changed.
  @discardableResult
  public mutating func note(_ e: InputEvent, now: Int64) -> Bool {
    guard e.kind == .keyDown || e.kind == .keyUp else { return false }
    if e.kind == .keyDown {
      if e.flags & InputEvent.isRepeat != 0 { return false }
      if Self.repeats(e.code) {
        key = e
        next = now + delay
      } else if key != nil {
        key?.modifiers = e.modifiers
      }
      return true
    }
    if let k = key, k.code == e.code {
      key = nil
      return true
    }
    if key != nil { key?.modifiers = e.modifiers }
    return false
  }

  /// Ends the repeat, whatever key is held: its window lost the focus or went, or a prompt or the lock took the
  /// keys. Whether one was repeating.
  @discardableResult
  public mutating func cancel() -> Bool {
    defer { key = nil }
    return key != nil
  }

  /// Whether a repeat due now may go on: the focus is still in the window the key went down in, and nothing
  /// else (the prompt, the lock) has the keys. If not the repeat ends: a repeat is never the press of a key in a
  /// window that didn't get it.
  public mutating func permits(focused: UInt32, taken: Bool) -> Bool {
    guard key != nil, taken || window == 0 || focused != window else { return true }
    cancel()
    return false
  }

  /// When the next repeat is due, or nil with no key repeating.
  public var deadline: Int64? { key == nil ? nil : next }

  /// The repeats due by `now`, oldest first, the next one set an interval
  /// after the last due. A thread that was late makes up the repeats it
  /// missed, but never more than `limit`: after that it starts again from
  /// now, so a stall isn't a burst.
  public mutating func take(now: Int64, limit: Int = 4) -> [InputEvent] {
    guard var e = key, now >= next else { return [] }
    e.flags |= InputEvent.isRepeat
    var out: [InputEvent] = []
    while now >= next, out.count < limit {
      e.time = next
      out.append(e)
      next += interval
    }
    if now >= next { next = now + interval }
    return out
  }
}
