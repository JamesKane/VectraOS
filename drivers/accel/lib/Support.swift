// SPDX-License-Identifier: BSD-3-Clause

// The accelerator class's memory budget (D208 point 4) and the words of its text files.

import Sys

/// What a device's sessions hold of its memory in all: a session's own state, a model's memory (its weights and
/// work region) and the client buffers pinned for the device. One budget for the device, as the video class's
/// (Node names no caller to charge, D207); `clone`, `load` and an attach fail when it is spent.
public final class AccelBudget: @unchecked Sendable {
  public let limit: Int
  let lock = Lock()
  var used = 0
  var refused = 0

  public init(limit: Int) { self.limit = limit }

  /// Charges `bytes`, or says the budget is spent (nothing charged).
  public func charge(_ bytes: Int) -> Bool {
    lock.withLock {
      guard bytes >= 0, used + bytes <= limit else {
        refused += 1
        return false
      }
      used += bytes
      return true
    }
  }

  public func release(_ bytes: Int) { lock.withLock { used = max(0, used - bytes) } }
  public var charged: Int { lock.withLock { used } }
  public var refusals: Int { lock.withLock { refused } }
}

/// Words and numbers of a text file's lines, with no Foundation.
public enum AccelText {
  public static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  /// `text`'s lines as words (spaces and tabs separate; blank lines go).
  public static func lines(_ text: String) -> [[String]] {
    var out: [[String]] = []
    var words: [String] = []
    var word: [UInt8] = []
    for c in text.utf8 + [0x0A] {
      if c == 0x0A || c == 0x0D || c == 0x20 || c == 0x09 {
        if !word.isEmpty {
          words.append(String(decoding: word, as: UTF8.self))
          word = []
        }
        if c == 0x0A || c == 0x0D, !words.isEmpty {
          out.append(words)
          words = []
        }
      } else {
        word.append(c)
      }
    }
    return out
  }

  public static func number(_ s: String) -> Int? {
    var n = 0
    var any = false
    for c in s.utf8 {
      guard c >= 0x30, c <= 0x39, n < 1 << 40 else { return nil }
      n = n * 10 + Int(c - 0x30)
      any = true
    }
    return any ? n : nil
  }

  /// What `key ` is followed by in the first line of `text` that starts with it.
  public static func field(_ text: String, _ key: String) -> String? {
    for l in text.utf8.split(whereSeparator: { $0 == 0x0A }) {
      let line = String(decoding: l, as: UTF8.self)
      if line.utf8.starts(with: (key + " ").utf8) { return String(decoding: Array(line.utf8.dropFirst(key.utf8.count + 1)), as: UTF8.self) }
    }
    return nil
  }
}

/// A session's ctl lines, parsed.
public enum AccelCommand: Equatable, Sendable {
  case load
  case unload
  case abort
  case close

  public static func parse(_ words: [String]) -> AccelCommand? {
    guard words.count == 1 else { return nil }
    let verb = words[0]
    if AccelText.same(verb, "load") { return .load }
    if AccelText.same(verb, "unload") { return .unload }
    if AccelText.same(verb, "abort") { return .abort }
    if AccelText.same(verb, "close") { return .close }
    return nil
  }
}
