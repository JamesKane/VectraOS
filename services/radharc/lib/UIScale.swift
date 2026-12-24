// SPDX-License-Identifier: BSD-3-Clause

// An output's UI scale (D203): n/120 of a logical pixel to a device pixel, from 120 (100%) to 360 (300%). The units
// are the SDK's (`Configure.scale`), so that Radharc and a client's painter agree on the factor exactly. Whole
// percents map onto them: 25% steps are whole numbers of 120ths (125% is 150, 150% is 180), and any other percent is
// rounded to the nearest 120th.

import IPC

public enum UIScale {
  public static let one = 120, least = 120, most = 360

  /// `s` kept within 100% and 300%.
  public static func clamp(_ s: Int) -> Int { min(most, max(least, s)) }

  /// A percent as a scale in 120ths, kept within 100% and 300%.
  public static func scale(percent p: Int) -> Int { clamp((p * 6 + 2) / 5) }

  /// A scale in 120ths as a whole percent.
  public static func percent(_ s: Int) -> Int { (s * 5 + 3) / 6 }

  /// `v` logical pixels at scale `s`, in whole device pixels: at least one for a length that isn't zero.
  public static func device(_ v: Int, _ s: Int) -> Int {
    guard v != 0 else { return 0 }
    let d = (v * s + one / 2) / one
    return v > 0 ? max(1, d) : min(-1, d)
  }

  /// `px` device pixels as logical pixels at scale `s`, to the nearest. `device` takes a size back to the same
  /// logical size, always: a window the client asked `v` of is `device(v)` pixels and is told `v`, and a painter at
  /// the scale snaps `v` to those very pixels (UICore rounds the same way), so it fills the buffer to its last
  /// pixel.
  public static func logical(_ px: Int, _ s: Int) -> Int { px <= 0 ? px : max(1, (px * one + s / 2) / s) }

  /// `px` device pixels as the fewest logical pixels that reach them: a window whose size comes from the screen (the
  /// desktop, a fullscreen or a tiled one) is told this one, so that what its client draws at the scale fills the
  /// whole buffer.
  public static func logicalCovering(_ px: Int, _ s: Int) -> Int { px <= 0 ? px : (px * one + s - 1) / s }

  /// `px` as the pixels of a whole logical size at `s`: within a pixel of it, and the same at 100%. A window
  /// resized to it is told a size its client draws, at the scale, to the last pixel.
  public static func fit(_ px: Int, _ s: Int) -> Int { px <= 0 ? px : device(logical(px, s), s) }

  /// The painter's factor, logical to device pixels, of a scale in 120ths.
  public static func factor(_ s: Int) -> Float { Float(s) / Float(one) }

  /// The scale a window of an output is at, given the output's pixel size and, if known, its width in millimetres:
  /// the screen is 1280 by 720 logical pixels at most, so a 1920 by 1080 one is 150% (the storyboard's size, SC2)
  /// and a 4K one 300%, in 25% steps. A screen whose EDID gives its width in millimetres is at the larger of that
  /// and its density's scale (96 dpi is 100%), so a small, dense screen is not left tiny and a large one is never
  /// made smaller than its pixels say. 100% to 300%.
  public static func automatic(width: Int, height: Int, millimetres: Int = 0) -> Int {
    guard width > 0, height > 0 else { return one }
    // In hundredths of a pixel's worth, the smaller of the two axes against 1280 by 720.
    let byPixels = min(width * 100 / 1280, height * 100 / 720)
    var percent = byPixels
    if millimetres > 0 {
      let dpi = width * 254 / (millimetres * 10)
      if dpi >= 60 && dpi <= 600 { percent = max(percent, dpi * 100 / 96) }
    }
    return scale(percent: (percent + 12) / 25 * 25)
  }

  /// The width in millimetres an EDID's base block gives (byte 21, in centimetres); 0 if it has none or isn't one.
  public static func edidWidthMillimetres(_ edid: [UInt8]) -> Int {
    guard edid.count >= 128, edid[0] == 0, edid[1] == 0xFF, edid[7] == 0 else { return 0 }
    return Int(edid[21]) * 10
  }

  /// The percent a word names: `auto` or `automatic` is 0, a whole number from 100 to 300 (with or without its `%`)
  /// itself; nil if it is neither.
  public static func percent(word: String) -> Int? {
    let w = Array(word.utf8)
    func same(_ s: String) -> Bool { w.count == s.utf8.count && zip(w, s.utf8).allSatisfy { $0 | 0x20 == $1 } }
    if same("auto") || same("automatic") { return 0 }
    var n = 0, digits = 0
    for b in w where b != 0x25 {
      guard b >= 0x30 && b <= 0x39, digits < 4 else { return nil }
      n = n * 10 + Int(b - 0x30)
      digits += 1
    }
    return digits > 0 && n >= 100 && n <= 300 ? n : nil
  }

  /// The scale's word, as `ctl` and `status` say it: `150%`.
  public static func word(_ s: Int) -> String { String(percent(s)) + "%" }
}

extension RadharcIPC.Configure {
  /// What a client makes of this configure and the `scaling` before it (D203): its size in logical pixels, the
  /// buffer's in device pixels, and the scale in 120ths. Without a scaling for this configure (a window that didn't
  /// ask for them, or a Radharc before protocol 14) the logical size is the pixels, at 100%.
  public func units(_ s: RadharcIPC.Scaling?) -> (width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, scale: Int) {
    if let s, s.seq == seq, s.scale >= UInt32(UIScale.least), s.scale <= UInt32(UIScale.most), s.width > 0, s.height > 0 {
      return (Int(s.width), Int(s.height), Int(width), Int(height), Int(s.scale))
    }
    return (Int(width), Int(height), Int(width), Int(height), UIScale.one)
  }
}

/// What a client has been told of its window's size: the configure in force and the scale last heard of (D203). The two are
/// events of their own, so a configure may be read before the scale it is at.
public struct WindowUnits: Sendable {
  public private(set) var configure: RadharcIPC.Configure
  public private(set) var scaling: RadharcIPC.Scaling?

  /// A window's first configure. A popup's is known before Radharc says its scale: it is its owner's (`scale`, in 120ths), and
  /// its size the points asked for.
  public init(_ first: RadharcIPC.Configure, scale: UInt32? = nil, width: UInt32 = 0, height: UInt32 = 0) {
    configure = first
    if let scale { scaling = RadharcIPC.Scaling(seq: first.seq, width: width, height: height, scale: scale) }
  }

  public mutating func take(_ c: RadharcIPC.Configure) { configure = c }

  /// Takes a scale. True if it makes another size or scale of the configure in force: a program that was given that one is
  /// given it again.
  public mutating func take(_ s: RadharcIPC.Scaling) -> Bool {
    let before = units
    let ofThis = s.seq == configure.seq
    scaling = s
    return ofThis && units != before
  }

  /// The configure in force as `Configure.units` has it.
  public var units: (width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, scale: Int) { configure.units(scaling) }
}
