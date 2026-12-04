// SPDX-License-Identifier: BSD-3-Clause

// What a test of a VP9 decoder needs (D4: nothing third-party goes on the device): the IVF container the sample
// stream comes in, the uncompressed header of a VP9 frame (VP9 bitstream specification, section 6.2, a public
// document), and the pictures the sample was made from. VP9 has no raw-sample coding unit to write a stream of
// our own with, so the sample is a stream a VP9 encoder made of known pictures in its lossless mode: a decoder's
// output is then the pictures themselves, byte for byte (the file's provenance is in docs/provenance.md).

public enum IVF {
  public struct File: Equatable, Sendable {
    /// The four-character code of the codec (`VP90`).
    public var fourCC: [UInt8]
    public var width: Int
    public var height: Int
    /// Each frame's bytes, as the container holds them (for VP9 one frame, or a superframe).
    public var frames: [[UInt8]]
  }

  static func le16(_ b: [UInt8], _ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
  static func le32(_ b: [UInt8], _ at: Int) -> Int { le16(b, at) | le16(b, at + 2) << 16 }

  /// The frames of an IVF file, or nil if its header or a frame's length is not what the format says.
  public static func parse(_ bytes: [UInt8]) -> File? {
    guard bytes.count >= 32, Array(bytes[0..<4]) == [0x44, 0x4B, 0x49, 0x46], le16(bytes, 4) == 0 else { return nil }
    let headerSize = le16(bytes, 6)
    guard headerSize >= 32, headerSize <= bytes.count else { return nil }
    var frames: [[UInt8]] = []
    var at = headerSize
    let count = le32(bytes, 24)
    while at + 12 <= bytes.count {
      let n = le32(bytes, at)
      guard at + 12 + n <= bytes.count else { return nil }
      frames.append(Array(bytes[(at + 12)..<(at + 12 + n)]))
      at += 12 + n
    }
    guard at == bytes.count, frames.count == count else { return nil }
    return File(fourCC: Array(bytes[8..<12]), width: le16(bytes, 12), height: le16(bytes, 14), frames: frames)
  }
}

public enum VP9Header {
  public struct Info: Equatable, Sendable {
    public var profile: Int
    public var showExistingFrame: Bool
    public var keyFrame: Bool
    public var showFrame: Bool
    /// A key frame's size (0 for another).
    public var width: Int
    public var height: Int
    /// A key frame's base quantiser index and whether any delta is coded: with index 0 and none the frame is
    /// lossless (7.2.9).
    public var baseQIndex: Int
    public var lossless: Bool
  }

  /// A frame's first fields (6.2): nil for a frame that isn't a VP9 frame, or ends early. Fields after the frame type
  /// are read only for a key frame, whose header carries no references.
  public static func parse(_ frame: [UInt8]) -> Info? {
    var r = StreamBitReader(frame)
    guard r.bits(2) == 2 else { return nil }
    let low = r.bit(), high = r.bit()
    let profile = high << 1 | low
    if profile == 3 { _ = r.bit() }
    let existing = r.bit() == 1
    if existing { return Info(profile: profile, showExistingFrame: true, keyFrame: false, showFrame: true, width: 0, height: 0, baseQIndex: 0, lossless: false) }
    let key = r.bit() == 0
    let show = r.bit() == 1
    let errorResilient = r.bit() == 1
    guard key else {
      return r.failed ? nil : Info(profile: profile, showExistingFrame: false, keyFrame: false, showFrame: show, width: 0, height: 0, baseQIndex: 0, lossless: false)
    }
    guard r.bits(24) == 0x498342 else { return nil }
    // color_config: bit depth for profiles 2 and 3, the color space (not RGB: 7), the range, and for profiles 1 and 3 the subsampling.
    if profile >= 2 { _ = r.bit() }
    let space = r.bits(3)
    if space != 7 {
      _ = r.bit()
      if profile == 1 || profile == 3 {
        _ = r.bits(2)
        _ = r.bit()
      }
    } else if profile == 1 || profile == 3 {
      _ = r.bit()
    }
    let w = r.bits(16) + 1, h = r.bits(16) + 1
    if r.bit() == 1 { _ = r.bits(32) }  // render_size
    if !errorResilient {
      _ = r.bit()  // refresh_frame_context
      _ = r.bit()  // frame_parallel_decoding_mode
    }
    _ = r.bits(2)  // frame_context_idx
    // loop_filter_params
    _ = r.bits(6)
    _ = r.bits(3)
    if r.bit() == 1 {  // loop_filter_delta_enabled
      if r.bit() == 1 {  // loop_filter_delta_update
        for _ in 0..<4 { if r.bit() == 1 { _ = r.bits(7) } }
        for _ in 0..<2 { if r.bit() == 1 { _ = r.bits(7) } }
      }
    }
    // quantization_params
    let q = r.bits(8)
    var deltas = false
    for _ in 0..<3 {
      if r.bit() == 1 {
        deltas = true
        _ = r.bits(5)
      }
    }
    guard !r.failed else { return nil }
    return Info(profile: profile, showExistingFrame: false, keyFrame: true, showFrame: show, width: w, height: h, baseQIndex: q, lossless: q == 0 && !deltas)
  }
}

public enum VP9Sample {
  public static let width = 160
  public static let height = 144
  /// Pictures in the sample: two of the PCM streams' patterns, then four of the encoder test's.
  public static let pictures = 6

  /// Picture `frame` of the sample as nv12 with no padding.
  public static func nv12(frame: Int) -> [UInt8] {
    frame < 2
      ? PCMStream.nv12(width: width, height: height, frame: frame) : H264TestPictures.nv12(width: width, height: height, frame: frame)
  }

  /// The pictures as planar I420, one after the other: what the encoder was given.
  public static func i420() -> [UInt8] {
    var out: [UInt8] = []
    for f in 0..<pictures {
      let nv12 = nv12(frame: f)
      out += nv12[0..<(width * height)]
      for i in 0..<(width * height / 4) { out.append(nv12[width * height + 2 * i]) }
      for i in 0..<(width * height / 4) { out.append(nv12[width * height + 2 * i + 1]) }
    }
    return out
  }
}
