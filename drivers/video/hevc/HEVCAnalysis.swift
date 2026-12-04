// SPDX-License-Identifier: BSD-3-Clause

// What a test needs to judge an HEVC stream an encoder made (ITU-T H.265, clauses 7.3 and 7.4, a public document; D4:
// nothing third-party goes on the device): the stream split into its NAL units at the start codes, the sequence
// parameter set's profile, level and picture size, each slice's type, and the stream cut into pictures. How close
// two pictures are is `Closeness`'s, shared with H.264.

public enum HEVCAnalysis {
  /// A NAL unit: its type, its layer and temporal id, and its bytes after the two header bytes with the emulation
  /// prevention bytes removed (the RBSP, with its trailing bits).
  public struct NAL: Equatable, Sendable {
    public var type: Int
    public var layer: Int
    public var temporalID: Int
    public var rbsp: [UInt8]
    public var size: Int
    public var longStartCode: Bool
    /// Where the unit's start code begins in the stream, and where the unit ends.
    public var start: Int
    public var end: Int

    /// A slice segment (types 0 to 9 and 16 to 21).
    public var isSlice: Bool { type <= 9 || (type >= 16 && type <= 21) }
    /// An IRAP picture's slice (types 16 to 23).
    public var isIRAP: Bool { type >= 16 && type <= 23 }
  }

  /// The NAL units of an Annex B byte stream, in order.
  public static func split(_ stream: [UInt8]) -> [NAL] {
    var out: [NAL] = []
    for s in AnnexB.spans(stream) {
      guard s.end - s.body >= 3 else { continue }
      let h0 = stream[s.body], h1 = stream[s.body + 1]
      guard h0 & 0x80 == 0, h1 & 7 != 0 else { continue }
      out.append(
        NAL(
          type: Int(h0 >> 1 & 63), layer: Int(h0 & 1) << 5 | Int(h1 >> 3), temporalID: Int(h1 & 7) - 1,
          rbsp: AnnexB.unescape(Array(stream[(s.body + 2)..<s.end])), size: s.end - s.body, longStartCode: s.longStartCode,
          start: s.start, end: s.end))
    }
    return out
  }

  /// The stream cut into pictures (clause 7.4.2.4.4 for one slice segment or more a picture): a new picture starts at a slice
  /// segment with `first_slice_segment_in_pic_flag` set, and the parameter sets, SEI and delimiters before it belong to it.
  /// Each is the stream's own bytes.
  public static func accessUnits(_ stream: [UInt8]) -> [[UInt8]] {
    var out: [[UInt8]] = []
    var current: [UInt8] = []
    var hasSlice = false
    for u in split(stream) {
      var starts = false
      if hasSlice {
        // A parameter set, delimiter, SEI or similar after a slice starts the next picture.
        if u.type >= 32 && u.type <= 40 { starts = true }
        if u.isSlice, let first = u.rbsp.first { starts = first & 0x80 != 0 }
      }
      if starts {
        out.append(current)
        current = []
        hasSlice = false
      }
      current += stream[u.start..<u.end]
      if u.isSlice { hasSlice = true }
    }
    if !current.isEmpty { out.append(current) }
    return out
  }

  /// What the sequence parameter set says (clause 7.3.2.2).
  public struct SPS: Equatable, Sendable {
    public var profile: Int
    public var tier: Int
    /// `general_level_idc`: 30 times the level.
    public var level: Int
    public var id: Int
    public var chromaFormat: Int
    public var lumaDepth: Int
    public var chromaDepth: Int
    /// The coded size, and the cropped (visible) size.
    public var codedWidth: Int
    public var codedHeight: Int
    public var width: Int
    public var height: Int
    public var log2MinCodingBlock: Int
    public var log2CodingTreeBlock: Int
  }

  /// `profile_tier_level( 1, maxSubLayersMinus1 )`'s fields (clause 7.3.3), read past; its profile, tier and level.
  static func profileTierLevel(_ r: inout StreamBitReader, subLayers: Int) -> (profile: Int, tier: Int, level: Int) {
    _ = r.bits(2)
    let tier = r.bit()
    let profile = r.bits(5)
    _ = r.bits(32)
    _ = r.bits(4)
    _ = r.bits(32)
    _ = r.bits(12)
    let level = r.bits(8)
    var profilePresent: [Bool] = [], levelPresent: [Bool] = []
    for _ in 0..<subLayers {
      profilePresent.append(r.bit() == 1)
      levelPresent.append(r.bit() == 1)
    }
    if subLayers > 0 { for _ in subLayers..<8 { _ = r.bits(2) } }
    for i in 0..<subLayers {
      if profilePresent[i] { for _ in 0..<88 { _ = r.bit() } }
      if levelPresent[i] { _ = r.bits(8) }
    }
    return (profile, tier, level)
  }

  /// A sequence parameter set's RBSP (a NAL unit of type 33), or nil if it ends early.
  public static func parseSPS(_ rbsp: [UInt8]) -> SPS? {
    var r = StreamBitReader(rbsp)
    _ = r.bits(4)
    let subLayers = r.bits(3)
    _ = r.bit()
    let ptl = profileTierLevel(&r, subLayers: subLayers)
    let id = r.ue()
    let chroma = r.ue()
    if chroma == 3 { _ = r.bit() }
    let width = r.ue(), height = r.ue()
    var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
    if r.bit() == 1 {
      cropLeft = r.ue()
      cropRight = r.ue()
      cropTop = r.ue()
      cropBottom = r.ue()
    }
    let lumaDepth = r.ue() + 8
    let chromaDepth = r.ue() + 8
    _ = r.ue()
    let ordering = r.bit() == 1
    for _ in (ordering ? 0 : subLayers)...subLayers {
      _ = r.ue()
      _ = r.ue()
      _ = r.ue()
    }
    let minCB = r.ue() + 3
    let ctb = minCB + r.ue()
    guard !r.failed, width > 0, height > 0, width < 1 << 16, height < 1 << 16 else { return nil }
    let unitX = chroma == 1 || chroma == 2 ? 2 : 1
    let unitY = chroma == 1 ? 2 : 1
    return SPS(
      profile: ptl.profile, tier: ptl.tier, level: ptl.level, id: id, chromaFormat: chroma, lumaDepth: lumaDepth,
      chromaDepth: chromaDepth, codedWidth: width, codedHeight: height, width: width - unitX * (cropLeft + cropRight),
      height: height - unitY * (cropTop + cropBottom), log2MinCodingBlock: minCB, log2CodingTreeBlock: ctb)
  }

  /// A slice segment's `slice_type` (clause 7.4.7.1): 0 B, 1 P, 2 I, or nil for a unit that isn't the first slice segment
  /// of a picture or ends early. (The fields before it: the first-segment flag, for an IRAP picture the
  /// no-output flag, the parameter set's id.)
  public static func sliceType(_ nal: NAL) -> Int? {
    guard nal.isSlice else { return nil }
    var r = StreamBitReader(nal.rbsp)
    guard r.bit() == 1 else { return nil }
    if nal.isIRAP { _ = r.bit() }
    _ = r.ue()
    let t = r.ue()
    guard !r.failed, t < 3 else { return nil }
    return t
  }
}
