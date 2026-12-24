// SPDX-License-Identifier: BSD-3-Clause

// A PCI function as the bus manager describes it to the driver it hands it
// to (pci(3)): a line of the startup block's names, whose index is the
// argument of the function's handles. The manager writes the line and the
// driver host reads it, both through here:
//   pci REQUESTER id VVVV:DDDD CCSSPP [bar N BASE SIZE]... INTERRUPT
// with INTERRUPT one of `msix VECTORS CORE`, `msi VECTORS CORE` (a message
// line, written into the device already) and `wired NUMBER REFUSAL` (its
// pin's, and the status the kernel refused a message line with, 0 if it
// wasn't asked for one). REQUESTER, the id, BASE and SIZE are hexadecimal.
// A platform device, one ACPI names, is described the same way:
//   acpi PATH HID [bar N BASE SIZE]... [wired NUMBER 0]...
// its ranges as BARs, in their order, and a `wired` for each interrupt.

public struct GrantedFunction: Equatable, Sendable {
  public struct Window: Equatable, Sendable {
    public var bar: Int
    public var base: UInt64
    public var size: UInt64
    public init(bar: Int, base: UInt64, size: UInt64) {
      self.bar = bar
      self.base = base
      self.size = size
    }
  }

  public enum Interrupt: Equatable, Sendable {
    case none
    case wired(number: UInt64, refusal: UInt32)
    /// `core`: where the kernel steered the first vector.
    case message(msix: Bool, vectors: Int, core: UInt64)
  }

  /// Its place in the startup block's names.
  public var index = 0
  /// segment << 16 | bus << 8 | device << 3 | function.
  public var requester: UInt64
  public var vendor: UInt16
  public var device: UInt16
  /// Class, subclass and program interface.
  public var classCode: UInt32
  public var bars: [Window] = []
  public var interrupt = Interrupt.none
  /// A platform device's path, and its hardware id, as bytes: a short String
  /// kept in a struct has come out of it damaged on arm64 (CLAUDE.md). Empty
  /// for a PCI function.
  public var path: [UInt8] = []
  public var hid: [UInt8] = []
  /// The interrupts after its first, all of them wired.
  public var more: [UInt64] = []

  public init(requester: UInt64, vendor: UInt16, device: UInt16, classCode: UInt32) {
    self.requester = requester
    self.vendor = vendor
    self.device = device
    self.classCode = classCode
  }

  /// The platform device at `path`.
  public init(path: String, hid: String) {
    self.init(requester: 0, vendor: 0xFFFF, device: 0xFFFF, classCode: 0xFF_FFFF)
    for b in path.utf8 { self.path.append(b) }
    for b in hid.utf8 { self.hid.append(b) }
  }

  /// `bb:d.f`, hexadecimal, the bus in two digits.
  public var place: String {
    let bus = requester >> 8 & 0xFF
    return (bus < 16 ? "0" : "") + String(bus, radix: 16) + ":" + String(requester >> 3 & 0x1F, radix: 16) + "."
      + String(requester & 7, radix: 16)
  }

  public var text: String {
    var out = ""
    if !path.isEmpty {
      var bytes: [UInt8] = [0x61, 0x63, 0x70, 0x69, 0x20]  // "acpi "
      bytes += path + [0x20] + (hid.isEmpty ? [0x2D] : hid)
      out = String(decoding: bytes, as: UTF8.self)
    } else {
      out = "pci " + String(requester, radix: 16) + " id " + String(vendor, radix: 16) + ":" + String(device, radix: 16)
        + " " + String(classCode, radix: 16)
    }
    for b in bars {
      out += " bar " + String(b.bar) + " " + String(b.base, radix: 16) + " " + String(b.size, radix: 16)
    }
    switch interrupt {
    case .none: break
    case .wired(let number, let refusal): out += " wired " + String(number) + " " + String(refusal)
    case .message(let msix, let vectors, let core):
      out += (msix ? " msix " : " msi ") + String(vectors) + " " + String(core)
    }
    for n in more { out += " wired " + String(n) + " 0" }
    return out
  }

  /// The function `text` describes; nil for any other line, or one cut short.
  public init?(text: String) {
    var words: [String] = [], word: [UInt8] = []
    for b in text.utf8 {
      if b != 0x20 { word.append(b); continue }
      if !word.isEmpty { words.append(String(decoding: word, as: UTF8.self)) }
      word = []
    }
    if !word.isEmpty { words.append(String(decoding: word, as: UTF8.self)) }
    func same(_ i: Int, _ literal: StaticString) -> Bool { Self.same(words, i, literal) }
    func number(_ i: Int, radix: Int = 10) -> UInt64? { Self.number(words, i, radix: radix) }
    if same(0, "acpi"), words.count >= 3 {
      self.init(path: words[1], hid: same(2, "-") ? "" : words[2])
      guard takeRest(words, from: 3) else { return nil }
      return
    }
    guard same(0, "pci"), let requester = number(1, radix: 16), same(2, "id"), words.count > 4,
      let classCode = number(4, radix: 16), classCode <= 0xFF_FFFF
    else { return nil }
    let pair = Array(words[3].utf8)
    guard let colon = pair.firstIndex(of: 0x3A),
      let vendor = UInt16(String(decoding: pair[..<colon], as: UTF8.self), radix: 16),
      let device = UInt16(String(decoding: pair[(colon + 1)...], as: UTF8.self), radix: 16)
    else { return nil }
    self.init(requester: requester, vendor: vendor, device: device, classCode: UInt32(classCode))
    guard takeRest(words, from: 5) else { return nil }
  }

  private static func same(_ words: [String], _ i: Int, _ literal: StaticString) -> Bool {
    guard i < words.count, words[i].utf8.count == literal.utf8CodeUnitCount else { return false }
    var k = 0
    for b in words[i].utf8 {
      let c = unsafe literal.utf8Start[k]
      if b != c { return false }
      k += 1
    }
    return true
  }
  private static func number(_ words: [String], _ i: Int, radix: Int = 10) -> UInt64? {
    i < words.count ? UInt64(words[i], radix: radix) : nil
  }

  /// The BARs and interrupts in `words` from `i`; false for anything else.
  private mutating func takeRest(_ words: [String], from first: Int) -> Bool {
    var i = first
    while i < words.count {
      if Self.same(words, i, "bar"), let n = Self.number(words, i + 1), n < (path.isEmpty ? 6 : 8), let base = Self.number(words, i + 2, radix: 16),
        let size = Self.number(words, i + 3, radix: 16)
      {
        bars.append(Window(bar: Int(n), base: base, size: size))
        i += 4
      } else if Self.same(words, i, "wired"), let n = Self.number(words, i + 1), let why = Self.number(words, i + 2), why <= 0xFFFF_FFFF {
        if case .none = interrupt { interrupt = .wired(number: n, refusal: UInt32(why)) } else { more.append(n) }
        i += 3
      } else if Self.same(words, i, "msix") || Self.same(words, i, "msi"), let vectors = Self.number(words, i + 1), vectors <= 32,
        let core = Self.number(words, i + 2)
      {
        interrupt = .message(msix: Self.same(words, i, "msix"), vectors: Int(vectors), core: core)
        i += 3
      } else {
        return false
      }
    }
    return true
  }

  /// The functions a startup block's `names` describe, each with its index.
  public static func all(_ names: [String]) -> [GrantedFunction] {
    var out: [GrantedFunction] = []
    var i = 0
    while i < names.count {
      if var f = GrantedFunction(text: names[i]) {
        f.index = i
        out.append(f)
      }
      i += 1
    }
    return out
  }
}
