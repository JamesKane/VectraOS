// SPDX-License-Identifier: BSD-3-Clause

// A session's ctl lines (D207 point 1), parsed: `codec h264 dec`,
// `format nv12`, `size 1920 1080`, `option NAME VALUE`, `start`, `stop`,
// `flush in`, `flush out`, `reuse`, `close`.

/// Words and numbers of a text file's lines, with no Foundation.
public enum VideoText {
  /// Whether two strings hold the same bytes.
  public static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  /// `text`'s lines as words (spaces and tabs separate; blank lines go).
  public static func lines(_ text: String) -> [[String]] {
    var out: [[String]] = []
    var words: [String] = []
    var word: [UInt8] = []
    // Every byte of the text, and a newline after it to end the last line.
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

  /// A decimal number, or nil.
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

  /// `n` right-aligned in `width` columns.
  public static func pad(_ n: UInt64, _ width: Int) -> String {
    let digits = "\(n)"
    var s = ""
    var spaces = width - digits.utf8.count
    while spaces > 0 {
      s += " "
      spaces -= 1
    }
    return s + digits
  }
}

public enum VideoCommand: Equatable, Sendable {
  case codec(String, VideoDirection)
  case format(FrameFormat)
  case size(Int, Int)
  case option(String, String)
  case start
  case stop
  case flushIn
  case flushOut
  case reuse
  case close

  /// One line's words as a command, or nil if they aren't one.
  public static func parse(_ words: [String]) -> VideoCommand? {
    guard let verb = words.first else { return nil }
    if VideoText.same(verb, "codec"), words.count == 3, let d = VideoDirection.named(words[2]) { return .codec(words[1], d) }
    if VideoText.same(verb, "format"), words.count == 2, let f = FrameFormat.named(words[1]) { return .format(f) }
    if VideoText.same(verb, "size"), words.count == 3, let w = VideoText.number(words[1]), let h = VideoText.number(words[2]),
      w > 0, h > 0, w <= 65536, h <= 65536
    {
      return .size(w, h)
    }
    if VideoText.same(verb, "option"), words.count == 3 { return .option(words[1], words[2]) }
    if VideoText.same(verb, "start"), words.count == 1 { return .start }
    if VideoText.same(verb, "stop"), words.count == 1 { return .stop }
    if VideoText.same(verb, "flush"), words.count == 2 {
      if VideoText.same(words[1], "in") { return .flushIn }
      if VideoText.same(words[1], "out") { return .flushOut }
    }
    if VideoText.same(verb, "reuse"), words.count == 1 { return .reuse }
    if VideoText.same(verb, "close"), words.count == 1 { return .close }
    return nil
  }
}
