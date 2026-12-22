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

  public init(requester: UInt64, vendor: UInt16, device: UInt16, classCode: UInt32) {
    self.requester = requester
    self.vendor = vendor
    self.device = device
    self.classCode = classCode
  }

  /// `bb:d.f`, hexadecimal, the bus in two digits.
  public var place: String {
    let bus = requester >> 8 & 0xFF
    return (bus < 16 ? "0" : "") + String(bus, radix: 16) + ":" + String(requester >> 3 & 0x1F, radix: 16) + "."
      + String(requester & 7, radix: 16)
  }

  public var text: String {
    var out = "pci " + String(requester, radix: 16) + " id " + String(vendor, radix: 16) + ":" + String(device, radix: 16)
      + " " + String(classCode, radix: 16)
    for b in bars {
      out += " bar " + String(b.bar) + " " + String(b.base, radix: 16) + " " + String(b.size, radix: 16)
    }
    switch interrupt {
    case .none: break
    case .wired(let number, let refusal): out += " wired " + String(number) + " " + String(refusal)
    case .message(let msix, let vectors, let core):
      out += (msix ? " msix " : " msi ") + String(vectors) + " " + String(core)
    }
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
    func same(_ i: Int, _ literal: StaticString) -> Bool {
      guard i < words.count, words[i].utf8.count == literal.utf8CodeUnitCount else { return false }
      var k = 0
      for b in words[i].utf8 {
        let c = unsafe literal.utf8Start[k]
        if b != c { return false }
        k += 1
      }
      return true
    }
    func number(_ i: Int, radix: Int = 10) -> UInt64? { i < words.count ? UInt64(words[i], radix: radix) : nil }
    guard same(0, "pci"), let requester = number(1, radix: 16), same(2, "id"), words.count > 4,
      let classCode = number(4, radix: 16), classCode <= 0xFF_FFFF
    else { return nil }
    let pair = Array(words[3].utf8)
    guard let colon = pair.firstIndex(of: 0x3A),
      let vendor = UInt16(String(decoding: pair[..<colon], as: UTF8.self), radix: 16),
      let device = UInt16(String(decoding: pair[(colon + 1)...], as: UTF8.self), radix: 16)
    else { return nil }
    self.init(requester: requester, vendor: vendor, device: device, classCode: UInt32(classCode))
    var i = 5
    while i < words.count {
      if same(i, "bar"), let n = number(i + 1), n < 6, let base = number(i + 2, radix: 16), let size = number(i + 3, radix: 16) {
        bars.append(Window(bar: Int(n), base: base, size: size))
        i += 4
      } else if same(i, "wired"), let n = number(i + 1), let why = number(i + 2), why <= 0xFFFF_FFFF {
        interrupt = .wired(number: n, refusal: UInt32(why))
        i += 3
      } else if same(i, "msix") || same(i, "msi"), let vectors = number(i + 1), vectors <= 32, let core = number(i + 2) {
        interrupt = .message(msix: same(i, "msix"), vectors: Int(vectors), core: core)
        i += 3
      } else {
        return nil
      }
    }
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
