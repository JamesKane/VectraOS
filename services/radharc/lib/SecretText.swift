// SPDX-License-Identifier: BSD-3-Clause

// What a person types that Radharc must not keep: an encrypted volume's
// passphrase (fs(4)). It has one place, which no copy of a question holds,
// and is overwritten when it is taken or thrown away.

@safe public final class SecretText: @unchecked Sendable {
  public static let most = 128
  let runes: UnsafeMutablePointer<UInt32>
  public private(set) var count = 0

  public init() {
    unsafe runes = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.most)
    unsafe runes.initialize(repeating: 0, count: Self.most)
  }

  deinit {
    wipe()
    unsafe runes.deallocate()
  }

  func append(_ rune: UInt32) -> Bool {
    guard count < Self.most else { return false }
    unsafe runes[count] = rune
    count += 1
    return true
  }

  func removeLast() -> Bool {
    guard count > 0 else { return false }
    count -= 1
    unsafe runes[count] = 0
    unsafe Self.keep(runes)
    return true
  }

  public func wipe() {
    for i in 0..<Self.most { unsafe runes[i] = 0 }
    count = 0
    unsafe Self.keep(runes)
  }

  /// `word`, then the text in UTF-8, in one buffer that never moves: the
  /// caller's to wipe. The text is wiped here.
  public func take(after word: String) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(word.utf8.count + 4 * Self.most)
    out += word.utf8
    for i in 0..<count {
      let r = unsafe runes[i]
      switch r {
      case 0..<0x80: out.append(UInt8(r))
      case 0x80..<0x800:
        out.append(UInt8(0xC0 | r >> 6))
        out.append(UInt8(0x80 | r & 0x3F))
      case 0x800..<0x1_0000:
        out.append(UInt8(0xE0 | r >> 12))
        out.append(UInt8(0x80 | r >> 6 & 0x3F))
        out.append(UInt8(0x80 | r & 0x3F))
      default:
        out.append(UInt8(0xF0 | r >> 18 & 7))
        out.append(UInt8(0x80 | r >> 12 & 0x3F))
        out.append(UInt8(0x80 | r >> 6 & 0x3F))
        out.append(UInt8(0x80 | r & 0x3F))
      }
    }
    wipe()
    return out
  }

  public static func wipe(_ bytes: inout [UInt8]) {
    unsafe bytes.withUnsafeMutableBytes { b in
      for i in 0..<b.count { unsafe b.storeBytes(of: 0, toByteOffset: i, as: UInt8.self) }
      unsafe keep(b.baseAddress)
    }
    bytes.removeAll()
  }

  /// The stores before it are made: what they wrote is read here, as far as the optimizer knows.
  @inline(never)
  static func keep(_ p: UnsafeRawPointer?) {}
}

/// A new passphrase, typed twice, since a slip in one typed once would make
/// something nobody can open. The first is kept here until the second has
/// come, and is overwritten then, whatever came of it.
public struct NewSecret {
  var first: [UInt8] = []

  public enum Step: Equatable, Sendable {
    /// The first: to be typed again.
    case again
    /// The second is another: to be started again, both gone.
    case differ
    /// The two are the same, the caller's to use and wipe.
    case same
  }

  public init() {}

  /// No first one waits for its second.
  public var isEmpty: Bool { first.isEmpty }

  /// `line`, the next one typed: moved out of the caller's hands unless it is `same`.
  public mutating func typed(_ line: inout [UInt8]) -> Step {
    if first.isEmpty {
      swap(&first, &line)
      return .again
    }
    let same = first == line
    SecretText.wipe(&first)
    guard same else {
      SecretText.wipe(&line)
      return .differ
    }
    return .same
  }

  public mutating func wipe() { SecretText.wipe(&first) }
}
