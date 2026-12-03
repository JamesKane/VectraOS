// SPDX-License-Identifier: BSD-3-Clause

// A writer of H.264 streams of our own, for testing a decoder (D4: nothing third-party goes on the device): a
// Baseline stream (profile 66, CAVLC, one slice a picture) whose every macroblock is I_PCM, so the pixels are the
// stream's own bytes and a decoder's output is exactly checkable, byte for byte. Every picture is an IDR, so a
// decoder outputs each as it comes (the picture order count's type is 2). The pixels of a frame are a pattern
// that depends on the frame's number and position, with no sample under 16, so a PCM byte is never 0.
//
//     let headers = PCMStream.parameterSets(width: 160, height: 144)
//     let unit0 = headers + PCMStream.picture(width: 160, height: 144, frame: 0)
//     let expected = PCMStream.nv12(width: 160, height: 144, frame: 0)

public enum PCMStream {
  // MARK: Pixels

  /// The luma sample at (`x`, `y`) of frame `frame`: 16 to 235.
  public static func luma(frame: Int, x: Int, y: Int) -> UInt8 { UInt8(16 + (x * 3 + y * 5 + frame * 37) % 220) }

  /// The Cb sample at chroma position (`x`, `y`) of frame `frame`: 16 to 239.
  public static func cb(frame: Int, x: Int, y: Int) -> UInt8 { UInt8(16 + (x * 7 + y * 3 + frame * 53) % 224) }

  /// The Cr sample: 16 to 239.
  public static func cr(frame: Int, x: Int, y: Int) -> UInt8 { UInt8(16 + (x * 11 + y * 13 + frame * 29) % 224) }

  /// The frame as the decoder gives it in NV12 with no padding: the luma rows, then the chroma rows, Cb and Cr
  /// interleaved.
  public static func nv12(width: Int, height: Int, frame: Int) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(width * height * 3 / 2)
    for y in 0..<height { for x in 0..<width { out.append(luma(frame: frame, x: x, y: y)) } }
    for y in 0..<height / 2 {
      for x in 0..<width / 2 {
        out.append(cb(frame: frame, x: x, y: y))
        out.append(cr(frame: frame, x: x, y: y))
      }
    }
    return out
  }

  // MARK: Bits

  struct BitWriter {
    var bytes: [UInt8] = []
    var current: UInt8 = 0
    var count = 0

    mutating func bit(_ b: Int) {
      current = current << 1 | UInt8(b & 1)
      count += 1
      if count == 8 {
        bytes.append(current)
        current = 0
        count = 0
      }
    }

    mutating func bits(_ value: UInt32, _ n: Int) {
      var i = n - 1
      while i >= 0 {
        bit(Int(value >> UInt32(i) & 1))
        i -= 1
      }
    }

    /// An unsigned Exp-Golomb code.
    mutating func ue(_ v: UInt32) {
      let n = UInt64(v) + 1
      var length = 0
      while n >> UInt64(length + 1) != 0 { length += 1 }
      for _ in 0..<length { bit(0) }
      var i = length
      while i >= 0 {
        bit(Int(n >> UInt64(i) & 1))
        i -= 1
      }
    }

    /// A signed Exp-Golomb code.
    mutating func se(_ v: Int) { ue(v > 0 ? UInt32(2 * v - 1) : UInt32(-2 * v)) }

    /// Zero bits to the next byte.
    mutating func alignZero() { while count != 0 { bit(0) } }

    /// The RBSP trailing bits: a one, then zeros to the byte.
    mutating func trailing() {
      bit(1)
      alignZero()
    }
  }

  /// A NAL unit: a four-byte start code, the header (`reference` is nal_ref_idc, `type` the unit's type) and the
  /// RBSP with emulation prevention (a 3 after two zero bytes where the next byte is 3 or less).
  static func nal(reference: Int, type: Int, rbsp: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [0, 0, 0, 1, UInt8(reference << 5 | type)]
    var zeros = 0
    for b in rbsp {
      if zeros >= 2 && b <= 3 {
        out.append(3)
        zeros = 0
      }
      out.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    return out
  }

  /// The macroblocks across and down, for a size that is a multiple of 16.
  static func macroblocks(_ width: Int, _ height: Int) -> (across: Int, down: Int)? {
    guard width > 0, height > 0, width % 16 == 0, height % 16 == 0, width <= 4096, height <= 4096 else { return nil }
    return (width / 16, height / 16)
  }

  // MARK: Units

  /// The sequence and picture parameter sets (Baseline, level 2, 4 bits of frame number, no reordering, one
  /// reference, CAVLC, deblocking's control present), two NAL units. Nil for a size that isn't whole macroblocks.
  public static func parameterSets(width: Int, height: Int) -> [UInt8]? {
    guard let mb = macroblocks(width, height) else { return nil }
    var sps = BitWriter()
    sps.bits(66, 8)  // profile_idc: Baseline
    sps.bits(0, 8)  // the constraint flags and reserved bits
    sps.bits(20, 8)  // level_idc
    sps.ue(0)  // seq_parameter_set_id
    sps.ue(0)  // log2_max_frame_num_minus4
    sps.ue(2)  // pic_order_cnt_type
    sps.ue(1)  // max_num_ref_frames
    sps.bit(0)  // gaps_in_frame_num_value_allowed_flag
    sps.ue(UInt32(mb.across - 1))  // pic_width_in_mbs_minus1
    sps.ue(UInt32(mb.down - 1))  // pic_height_in_map_units_minus1
    sps.bit(1)  // frame_mbs_only_flag
    sps.bit(1)  // direct_8x8_inference_flag
    sps.bit(0)  // frame_cropping_flag
    sps.bit(0)  // vui_parameters_present_flag
    sps.trailing()
    var pps = BitWriter()
    pps.ue(0)  // pic_parameter_set_id
    pps.ue(0)  // seq_parameter_set_id
    pps.bit(0)  // entropy_coding_mode_flag: CAVLC
    pps.bit(0)  // bottom_field_pic_order_in_frame_present_flag
    pps.ue(0)  // num_slice_groups_minus1
    pps.ue(0)  // num_ref_idx_l0_default_active_minus1
    pps.ue(0)  // num_ref_idx_l1_default_active_minus1
    pps.bit(0)  // weighted_pred_flag
    pps.bits(0, 2)  // weighted_bipred_idc
    pps.se(0)  // pic_init_qp_minus26
    pps.se(0)  // pic_init_qs_minus26
    pps.se(0)  // chroma_qp_index_offset
    pps.bit(1)  // deblocking_filter_control_present_flag
    pps.bit(0)  // constrained_intra_pred_flag
    pps.bit(0)  // redundant_pic_cnt_present_flag
    pps.trailing()
    return nal(reference: 3, type: 7, rbsp: sps.bytes) + nal(reference: 3, type: 8, rbsp: pps.bytes)
  }

  /// Frame `frame` as one IDR slice of I_PCM macroblocks, a NAL unit. Nil for a size that isn't whole macroblocks.
  public static func picture(width: Int, height: Int, frame: Int) -> [UInt8]? {
    guard let mb = macroblocks(width, height) else { return nil }
    let coded = CodedFrame(
      idr: true, frameNum: 0, idrID: frame & 1, content: frame, pcm: [Bool](repeating: true, count: mb.across * mb.down))
    return picture(width: width, height: height, coded: coded)
  }

  /// One picture of a stream with references: what a decoder is to do with it (7.3.3, 7.3.4 and 7.3.5 of the
  /// standard give the syntax). An IDR picture is all I_PCM macroblocks. A P picture takes the previous picture
  /// as its one reference: each macroblock is either P_Skip (a copy of the reference's macroblock, as every motion
  /// vector is zero, 8.4.1.1: the neighbours' vectors are zero, whether skipped or intra) or I_PCM (its own
  /// samples), and its deblocking is off, so the output is exactly computable.
  public struct CodedFrame: Sendable, Equatable {
    public var idr: Bool
    /// frame_num (4 bits): 0 for an IDR picture, then one more for each picture, modulo 16.
    public var frameNum: Int
    /// idr_pic_id, which differs between neighbouring IDR pictures.
    public var idrID: Int
    /// The number of the pattern the picture's I_PCM macroblocks hold (`luma(frame:)` and the others).
    public var content: Int
    /// For a P picture, the macroblocks (in raster order) that are I_PCM; the rest are skipped. Ignored for an IDR.
    public var pcm: [Bool]
  }

  /// The pictures a pattern names: `I` an IDR picture, `S` a P picture all skipped (a copy of the previous
  /// picture), `M` a P picture mixing skipped and I_PCM macroblocks (about a fifth of them I_PCM, which ones
  /// depends on the picture's place). The first must be `I`. Each picture's content is its place in the stream.
  /// Nil for another character, a pattern that doesn't start with `I`, or a size that isn't whole macroblocks.
  public static func codedFrames(_ pattern: String, width: Int, height: Int) -> [CodedFrame]? {
    guard let mb = macroblocks(width, height) else { return nil }
    let count = mb.across * mb.down
    var out: [CodedFrame] = []
    var idrs = 0
    for c in pattern.utf8 {
      let index = out.count
      switch c {
      case 0x49:  // I
        out.append(CodedFrame(idr: true, frameNum: 0, idrID: idrs & 1, content: index, pcm: [Bool](repeating: true, count: count)))
        idrs += 1
      case 0x53, 0x4D:  // S, M
        guard let last = out.last else { return nil }
        var mask = [Bool](repeating: false, count: count)
        if c == 0x4D { for i in 0..<count { mask[i] = (i * 7 + index) % 5 == 0 } }
        out.append(CodedFrame(idr: false, frameNum: (last.frameNum + 1) % 16, idrID: 0, content: index, pcm: mask))
      default:
        return nil
      }
    }
    guard let first = out.first, first.idr else { return nil }
    return out
  }

  /// What each picture of `frames` decodes to, as nv12 with no padding, in decoding order (which is the output
  /// order here, as the picture order count's type is 2).
  public static func expected(width: Int, height: Int, frames: [CodedFrame]) -> [[UInt8]] {
    guard let mb = macroblocks(width, height) else { return [] }
    var lumaPlane = [UInt8](repeating: 0, count: width * height)
    var cbPlane = [UInt8](repeating: 0, count: width * height / 4)
    var crPlane = cbPlane
    var out: [[UInt8]] = []
    for f in frames {
      for my in 0..<mb.down {
        for mx in 0..<mb.across where f.idr || f.pcm[my * mb.across + mx] {
          for y in 0..<16 { for x in 0..<16 {
            lumaPlane[(my * 16 + y) * width + mx * 16 + x] = luma(frame: f.content, x: mx * 16 + x, y: my * 16 + y)
          } }
          for y in 0..<8 { for x in 0..<8 {
            cbPlane[(my * 8 + y) * (width / 2) + mx * 8 + x] = cb(frame: f.content, x: mx * 8 + x, y: my * 8 + y)
            crPlane[(my * 8 + y) * (width / 2) + mx * 8 + x] = cr(frame: f.content, x: mx * 8 + x, y: my * 8 + y)
          } }
        }
      }
      var nv12 = lumaPlane
      for i in 0..<cbPlane.count {
        nv12.append(cbPlane[i])
        nv12.append(crPlane[i])
      }
      out.append(nv12)
    }
    return out
  }

  /// A picture as one slice, a NAL unit: type 5 for an IDR picture, type 1 for a P picture (slice_type 5, every
  /// slice of the picture a P slice; one reference, no list modification, the reference marked by the sliding
  /// window). Nil for a size that isn't whole macroblocks or a mask of the wrong length.
  public static func picture(width: Int, height: Int, coded: CodedFrame) -> [UInt8]? {
    guard let mb = macroblocks(width, height), coded.pcm.count == mb.across * mb.down, coded.frameNum >= 0, coded.frameNum < 16
    else { return nil }
    var w = BitWriter()
    w.ue(0)  // first_mb_in_slice
    w.ue(coded.idr ? 7 : 5)  // slice_type: I, or P (all slices)
    w.ue(0)  // pic_parameter_set_id
    w.bits(UInt32(coded.frameNum), 4)  // frame_num
    if coded.idr {
      w.ue(UInt32(coded.idrID & 1))  // idr_pic_id
    } else {
      w.bit(0)  // num_ref_idx_active_override_flag
      w.bit(0)  // ref_pic_list_modification_flag_l0
    }
    if coded.idr {
      w.bit(0)  // no_output_of_prior_pics_flag
      w.bit(0)  // long_term_reference_flag
    } else {
      w.bit(0)  // adaptive_ref_pic_marking_mode_flag
    }
    w.se(0)  // slice_qp_delta
    w.ue(1)  // disable_deblocking_filter_idc: off
    var run = 0
    for index in 0..<(mb.across * mb.down) {
      if !coded.idr && !coded.pcm[index] {
        run += 1
        continue
      }
      if !coded.idr {
        w.ue(UInt32(run))  // mb_skip_run
        run = 0
      }
      let mx = index % mb.across, my = index / mb.across
      let frame = coded.content
      w.ue(coded.idr ? 25 : 30)  // mb_type: I_PCM (a P slice's I types follow its five P types)
      w.alignZero()
      for y in 0..<16 { for x in 0..<16 { w.bytes.append(luma(frame: frame, x: mx * 16 + x, y: my * 16 + y)) } }
      for y in 0..<8 { for x in 0..<8 { w.bytes.append(cb(frame: frame, x: mx * 8 + x, y: my * 8 + y)) } }
      for y in 0..<8 { for x in 0..<8 { w.bytes.append(cr(frame: frame, x: mx * 8 + x, y: my * 8 + y)) } }
    }
    if run > 0 { w.ue(UInt32(run)) }  // the last macroblocks skipped: the slice ends after the run
    w.trailing()
    return nal(reference: 3, type: coded.idr ? 5 : 1, rbsp: w.bytes)
  }

  /// The access unit of `coded`: the first carries the parameter sets.
  public static func accessUnit(width: Int, height: Int, coded: CodedFrame, first: Bool) -> [UInt8]? {
    guard let pic = picture(width: width, height: height, coded: coded) else { return nil }
    if first, let sets = parameterSets(width: width, height: height) { return sets + pic }
    return pic
  }

  /// The access unit of frame `frame`: the first carries the parameter sets, the rest are their picture alone.
  public static func accessUnit(width: Int, height: Int, frame: Int) -> [UInt8]? {
    guard let pic = picture(width: width, height: height, frame: frame) else { return nil }
    if frame == 0, let sets = parameterSets(width: width, height: height) { return sets + pic }
    return pic
  }
}
