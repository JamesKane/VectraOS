// SPDX-License-Identifier: BSD-3-Clause

// An H.264 or HEVC encoder session's side of the firmware's conversation (linlon-vpu 03 sections 3.5.3, 3.5.8 to 3.5.10 and
// 3.9): the options queued before the session first runs, the `PARAM` messages that set its quantiser and frame
// rate, and the descriptors: raw `FRAME`s on the input ring and empty `BITSTREAM`s on the output ring, the reverse
// of the decoder's. What the firmware returns is read by `VPUDecoderLink` (made with `encoder: true`).

/// The H.264 profiles and levels the firmware's option 3 takes (03 section 3.5.4).
public enum VPUH264 {
  public static let baseline: UInt16 = 1
  public static let main: UInt16 = 2
  public static let high: UInt16 = 3

  /// The profile named by a word of the class's `option profile`: a name, or the firmware's number.
  public static func profile(named text: String) -> UInt16? {
    let t = Array(text.utf8)
    func same(_ s: String) -> Bool {
      let u = Array(s.utf8)
      guard u.count == t.count else { return false }
      for i in 0..<u.count where u[i] | 0x20 != t[i] | 0x20 { return false }
      return true
    }
    if same("baseline") { return baseline }
    if same("main") { return main }
    if same("high") { return high }
    return nil
  }

  /// The firmware's level value for an H.264 `level_idc` (10 is level 1, 11 level 1.1, 30 level 3, 51 level 5.1;
  /// 09 is 1b as `level_idc` 9), through the table of 03 section 3.5.4; one that isn't in it is written as it is,
  /// which the firmware takes as `level_idc` unchecked (32 + the value).
  public static func level(idc: Int) -> UInt16? {
    let table: [(Int, UInt16)] = [
      (10, 1), (9, 2), (11, 3), (12, 4), (13, 5), (20, 6), (21, 7), (22, 8), (30, 9), (31, 10), (32, 11), (40, 12),
      (41, 13), (42, 14), (50, 15), (51, 16), (52, 17), (60, 18), (61, 19), (62, 20),
    ]
    guard idc >= 0, idc <= 255 else { return nil }
    for (i, v) in table where i == idc { return v }
    return UInt16(32 + idc)
  }

  /// The least coded size the engine's encoder takes on a side, and the most (04 section 4.2.6).
  public static let minimumSide = 144
  public static let maximumSide = 8192
}

/// The HEVC profile and levels the firmware's option 3 takes (03 section 3.5.4).
public enum VPUHEVC {
  public static let main: UInt16 = 1

  /// The profile named by a word of the class's `option profile`: `main`, or the firmware's number 1.
  public static func profile(named text: String) -> UInt16? {
    let t = Array(text.utf8)
    func same(_ s: String) -> Bool {
      let u = Array(s.utf8)
      guard u.count == t.count else { return false }
      for i in 0..<u.count where u[i] | 0x20 != t[i] | 0x20 { return false }
      return true
    }
    return same("main") ? main : nil
  }

  /// The firmware's level value for a `general_level_idc` (30 times the level: 90 is level 3, 93 level 3.1, 120 level 4), in
  /// the main tier: the levels 1, 2, 2.1, 3, 3.1, 4, 4.1, 5, 5.1, 5.2, 6, 6.1 and 6.2 are numbered from 1, and the main tier
  /// of the k-th is 2k - 1 (03 section 3.5.4). Nil for a value that isn't a level.
  public static func level(idc: Int) -> UInt16? {
    let levels = [30, 60, 63, 90, 93, 120, 123, 150, 153, 156, 180, 183, 186]
    for (k, l) in levels.enumerated() where l == idc { return UInt16(2 * (k + 1) - 1) }
    return nil
  }
}

/// The codecs the engine's encoder runs: the firmware image decides, the options differ.
public enum VPUCodec: Equatable, Sendable {
  case h264
  case hevc
  case vp9
}

/// The `PARAM` types the encoder takes (03 section 3.5.10).
public enum VPUParam {
  public static let frameRate: UInt32 = 9
  public static let rateControl: UInt32 = 10
  /// The constant quantiser: a QP and the enable of the I-frame's EPR, two words (03 section 3.5.10 type 2). The board's
  /// firmware refuses types 12 to 14 with the one word the spec gives them, and takes them with two.
  public static let qp: UInt32 = 2
}

/// What an encoder session is set to before it runs.
public struct VPUEncoderOptions: Equatable, Sendable {
  /// The codec of the firmware the session runs.
  public var codec: VPUCodec = .h264
  public var profile: UInt16 = VPUH264.baseline
  /// The firmware's level value (`VPUH264.level(idc:)`, `VPUHEVC.level(idc:)`).
  public var level: UInt16 = 9
  /// The constant quantiser of every picture (0 to 51).
  public var qp: UInt32 = 26
  /// P pictures after each I picture (option 16).
  public var pPictures: UInt32 = 0
  /// Frames a second, as the stream's timing.
  public var frameRate: UInt32 = 30

  public init() {}

  /// Option numbers (03 section 3.5.3).
  static let nalFormatOption: UInt32 = 1
  static let escapingOption: UInt32 = 2
  static let profileLevelOption: UInt32 = 3
  static let pFramesOption: UInt32 = 16
  static let bFramesOption: UInt32 = 17
  static let gopTypeOption: UInt32 = 18
  static let tilesOption: UInt32 = 23
  static let cabacOption: UInt32 = 27

  /// `DEBUG`, the watchdog's off, `JOB`, then the encoder's options in the order of 03 section 3.9 (profile and level,
  /// P pictures, no B pictures, a low-delay GOP, CAVLC for Baseline, start codes with escaping), `GO` and `PING`.
  public func startMessages(cores: Int, frames: Int, debugLevel: UInt32 = 5) -> [VPUMessage] {
    var m = [
      VPUMessages.debug(level: debugLevel),
      VPUMessages.setOption(VPUOption.watchdogTimeout, 0),
      VPUMessages.job(cores: cores, frames: frames),
      VPUMessages.setOption(Self.profileLevelOption, UInt32(profile) | UInt32(level) << 16),
      VPUMessages.setOption(Self.bFramesOption, 0),
      VPUMessages.setOption(Self.pFramesOption, pPictures),
      VPUMessages.setOption(Self.gopTypeOption, 2),
    ]
    switch codec {
    case .h264:
      if profile == VPUH264.baseline { m.append(VPUMessages.setOption(Self.cabacOption, 0)) }
    case .hevc:
      // One tile: a row and a column (03 section 3.5.3 says the columns must be 0, but the board's firmware refuses that: "must have 0 < tile_cols <= 1").
      m.append(VPUMessages.setOption(Self.tilesOption, 1 | 1 << 16))
    case .vp9:
      break  // an encoder of VP9 isn't run: the codec is a decoder's
    }
    m.append(VPUMessages.setOption(Self.nalFormatOption, 1))
    m.append(VPUMessages.setOption(Self.escapingOption, 1))
    m.append(VPUMessages.go)
    m.append(VPUMessages.ping)
    return m
  }

  /// The `PARAM` messages for the input ring, before the first frame: rate control off, the frame rate, and the
  /// quantiser of each picture type (03 section 3.9: rate control, frame rate, fixed QPs).
  public func parameters() -> [VPUMessage] {
    [
      VPUBuffers.param(VPUParam.rateControl, [0, 0, 0]),
      VPUBuffers.param(VPUParam.frameRate, [frameRate << 16]),
      VPUBuffers.param(VPUParam.qp, [qp, 0]),
    ]
  }
}

extension VPUBuffers {
  public static let paramCode: UInt16 = 3003
  /// `FRAME` flags the host sets (03 section 3.5.8).
  public static let frameForceIDR: UInt32 = 0x400
  /// `BITSTREAM` flags the firmware sets on encoder output.
  public static let bitstreamSyncFrame: UInt32 = 0x20

  /// A `PARAM` message (03 section 3.5.10): its type, then its words.
  public static func param(_ type: UInt32, _ words: [UInt32]) -> VPUMessage {
    var b = [UInt8](repeating: 0, count: 4 + 4 * words.count)
    put32(&b, 0, type)
    for (i, w) in words.enumerated() { put32(&b, 4 + 4 * i, w) }
    return VPUMessage(code: paramCode, payload: b)
  }

  /// A raw frame for the encoder's input ring (72 bytes): NV12, planar, with its picture present. The size is the
  /// picture's; the maximum width and height say what the buffer holds, as for a decoder's (03 section 3.5.8).
  public static func rawFrame(
    handle: UInt64, tag: UInt64, flags: UInt32 = 0, width: Int, height: Int, planes: [UInt32], strides: [UInt32],
    maxWidth: UInt16, maxHeight: UInt16
  ) -> VPUMessage {
    var b = [UInt8](repeating: 0, count: 72)
    put64(&b, 0, handle)
    put64(&b, 8, tag)
    put32(&b, 16, flags | frameTopPresent)
    put16(&b, 20, UInt16(truncatingIfNeeded: height))
    put16(&b, 22, UInt16(truncatingIfNeeded: width))
    put16(&b, 24, formatNV12)
    for i in 0..<3 {
      put32(&b, 28 + 4 * i, i < planes.count ? planes[i] : 0)
      put32(&b, 52 + 4 * i, i < strides.count ? strides[i] : 0)
    }
    put16(&b, 64, maxWidth)
    put16(&b, 66, maxHeight)
    return VPUMessage(code: frameCode, payload: b)
  }

  /// The frame that ends an encoder's stream (03 section 3.9): NV12, the end-of-stream flag, no picture.
  public static func endOfStreamFrame(handle: UInt64, tag: UInt64) -> VPUMessage {
    var b = [UInt8](repeating: 0, count: 72)
    put64(&b, 0, handle)
    put64(&b, 8, tag)
    put32(&b, 16, frameEndOfStream)
    put16(&b, 24, formatNV12)
    return VPUMessage(code: frameCode, payload: b)
  }

  /// An empty `BITSTREAM` for the encoder's output ring, `allocated` bytes at `address`.
  public static func emptyBitstream(handle: UInt64, allocated: UInt32, address: UInt32) -> VPUMessage {
    bitstream(VPUBitstreamDescriptor(handle: handle, tag: 0, flags: 0, allocated: allocated, offset: 0, length: 0, address: address))
  }
}
