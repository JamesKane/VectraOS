// SPDX-License-Identifier: BSD-3-Clause

// The CIX Sky1's audio clock and reset unit (sky1-audio 01): one 64 KiB
// block of 32-bit registers at 0x07110000, in the audio power domain,
// whose 41 clock outputs are gated a bit at a time (several outputs share
// a bit, so a bit runs while any of its outputs is wanted), and whose 16
// block resets are active low (a bit clear holds its block in reset).
// Every change reads its word and writes it back with its bit alone
// changed. Written from the functional spec alone.

/// The block's registers, a word at a time.
public protocol AudssWindow: AnyObject {
  func load32(_ offset: Int) -> UInt32
  func store32(_ offset: Int, _ value: UInt32)
}

public enum AudssRegister {
  /// DSP control; bit 0 gates the DSP core clock (output 3).
  public static let infoHifi0 = 0x00
  public static let clockGate = 0x10
  public static let clockDivider = 0x14
  public static let clockMux = 0x18
  public static let masterClock = 0x70
  public static let softwareReset = 0x78
}

public enum AudssClock {
  public static let count = 41

  /// Output `id`'s gate, its register and bit; nil for an output with
  /// none (the fixed dividers 0, 1 and 2, and the DSP buses 4 and 5, run
  /// whenever the unit does), or an id the unit doesn't have.
  public static func gate(_ id: Int) -> (register: Int, bit: Int)? {
    switch id {
    case 3: return (AudssRegister.infoHifi0, 0)
    case 6: return (AudssRegister.clockGate, 16)
    case 7, 8: return (AudssRegister.clockGate, 14)  // the HDA's system and link clocks
    case 9: return (AudssRegister.clockGate, 15)
    case 10, 11: return (AudssRegister.clockGate, 10)
    case 12, 13: return (AudssRegister.clockGate, 11)
    case 14: return (AudssRegister.clockGate, 12)
    case 15: return (AudssRegister.clockGate, 13)
    case 16..<26: return (AudssRegister.clockGate, id - 16)  // I2S n's APB clock
    case 26..<36: return (AudssRegister.clockGate, id - 26)  // I2S n's core clock
    case 36..<41: return (AudssRegister.masterClock, id - 36)
    default: return nil
    }
  }

  public static func exists(_ id: Int) -> Bool { id >= 0 && id < count }
}

/// A `ctl` command.
public enum AudssCommand: Equatable, Sendable {
  case clock(Int, on: Bool)
  case reset(Int, ResetAction)

  public enum ResetAction: Equatable, Sendable {
    case assert, deassert
    case pulse(UInt32)
  }

  /// `clock N on|off`, `reset N assert|deassert`, `reset N pulse US`
  /// (numbers decimal or `0x` hexadecimal; a pulse at most 100000 µs).
  public static func parse(_ line: String) -> AudssCommand? {
    let words = line.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
      .map { Array($0) }
    guard words.count >= 3, let n = number(words[1]) else { return nil }
    let verb = words[0], what = words[2]
    if verb.elementsEqual("clock".utf8), words.count == 3 {
      if what.elementsEqual("on".utf8) { return .clock(Int(n), on: true) }
      if what.elementsEqual("off".utf8) { return .clock(Int(n), on: false) }
    } else if verb.elementsEqual("reset".utf8) {
      if words.count == 3, what.elementsEqual("assert".utf8) { return .reset(Int(n), .assert) }
      if words.count == 3, what.elementsEqual("deassert".utf8) { return .reset(Int(n), .deassert) }
      if words.count == 4, what.elementsEqual("pulse".utf8), let us = number(words[3]), us <= 100_000 {
        return .reset(Int(n), .pulse(UInt32(us)))
      }
    }
    return nil
  }

  static func number(_ w: [UInt8]) -> UInt64? {
    var digits = w[...]
    var radix: UInt64 = 10
    if w.count > 2, w[0] == 0x30, w[1] == 0x78 || w[1] == 0x58 {
      digits = w[2...]
      radix = 16
    }
    guard !digits.isEmpty, digits.count <= 10 else { return nil }
    var v: UInt64 = 0
    for c in digits {
      let d: UInt64
      switch c {
      case 0x30...0x39: d = UInt64(c - 0x30)
      case 0x61...0x66 where radix == 16: d = UInt64(c - 0x61) + 10
      case 0x41...0x46 where radix == 16: d = UInt64(c - 0x41) + 10
      default: return nil
      }
      v = v * radix + d
    }
    return v
  }
}

public enum AudssError: Error, Equatable, Sendable {
  case noSuchClock, noSuchReset
}

/// The unit: its outputs' wants, its gates and resets changed through
/// `window`. Not locked: its driver runs one command at a time.
public final class Audss {
  public static let resets = 16
  let window: AudssWindow
  /// How many times each output is on.
  public private(set) var wanted = [Int](repeating: 0, count: AudssClock.count)
  /// Waits `us` microseconds (a pulse's hold).
  public var wait: (UInt32) -> Void = { _ in }

  public init(_ window: AudssWindow) { self.window = window }

  func set(_ register: Int, _ bit: Int, _ on: Bool) {
    let word = window.load32(register)
    let next = on ? word | 1 << UInt32(bit) : word & ~(1 << UInt32(bit))
    if next != word { window.store32(register, next) }
  }

  /// Whether some output on `register`'s `bit` is wanted.
  func bitWanted(_ register: Int, _ bit: Int) -> Bool {
    for id in 0..<AudssClock.count where wanted[id] > 0 {
      if let g = AudssClock.gate(id), g.register == register, g.bit == bit { return true }
    }
    return false
  }

  public func run(_ c: AudssCommand) throws(AudssError) {
    switch c {
    case .clock(let id, let on):
      guard AudssClock.exists(id) else { throw .noSuchClock }
      if on {
        wanted[id] += 1
      } else if wanted[id] > 0 {
        wanted[id] -= 1
      }
      // Its bit runs while any of the outputs on it is wanted.
      if let g = AudssClock.gate(id) { set(g.register, g.bit, bitWanted(g.register, g.bit)) }
    case .reset(let index, let action):
      guard index >= 0, index < Self.resets else { throw .noSuchReset }
      switch action {
      case .assert: set(AudssRegister.softwareReset, index, false)
      case .deassert: set(AudssRegister.softwareReset, index, true)
      case .pulse(let us):
        // Held, released, and given as long again to come out of reset.
        set(AudssRegister.softwareReset, index, false)
        wait(us)
        set(AudssRegister.softwareReset, index, true)
        wait(us)
      }
    }
  }

  /// The status's register lines.
  public var registers: String {
    "gates 0x" + String(window.load32(AudssRegister.clockGate), radix: 16)
      + " resets 0x" + String(window.load32(AudssRegister.softwareReset), radix: 16)
      + " dividers 0x" + String(window.load32(AudssRegister.clockDivider), radix: 16)
      + " mux 0x" + String(window.load32(AudssRegister.clockMux), radix: 16) + "\n"
  }

  /// The outputs wanted now, a line: `wanted 7 8` (or `wanted none`).
  public var wantedLine: String {
    var s = "wanted"
    var any = false
    for id in 0..<AudssClock.count where wanted[id] > 0 {
      s += " " + String(id)
      any = true
    }
    return s + (any ? "\n" : " none\n")
  }
}
