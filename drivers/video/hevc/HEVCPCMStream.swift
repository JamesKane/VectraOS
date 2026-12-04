// SPDX-License-Identifier: BSD-3-Clause

// A writer of HEVC streams of our own, for testing a decoder (D4: nothing third-party goes on the device): a Main
// profile stream (profile_idc 1, 8-bit 4:2:0, one slice a picture) in which every coding tree block is one 16 by 16
// coding unit, so the stream's pictures are made of PCM coding units (their samples are the stream's own bytes, with
// the loop filters off) and, in P pictures, skipped coding units (a copy of the picture before, as every motion
// vector is zero). A decoder's output is then exactly checkable, byte for byte, as H.264's is (PCMStream, whose
// pictures, patterns and expected output it shares: the 16 by 16 block is the macroblock there and the coding tree
// block here). A picture's order is its decoding order (no reordering, the picture order count a number of 4 bits,
// the last IDR picture's POC 0).
//
//     let headers = HEVCPCMStream.parameterSets(width: 160, height: 144)
//     let unit1 = HEVCPCMStream.picture(width: 160, height: 144, coded: frames[1])

public enum HEVCPCMStream {
  /// The NAL unit types used (Table 7-1).
  public static let trailR = 1
  public static let idrWRADL = 19
  public static let vps = 32
  public static let sps = 33
  public static let pps = 34

  /// A NAL unit: a four-byte start code, the two header bytes (layer 0, temporal id 0) and the RBSP with emulation prevention.
  static func nal(type: Int, rbsp: [UInt8]) -> [UInt8] { AnnexB.unit(header: [UInt8(type << 1), 1], rbsp: rbsp) }

  /// The coding tree blocks across and down, for a size that is a multiple of 16.
  static func blocks(_ width: Int, _ height: Int) -> (across: Int, down: Int)? {
    guard width >= 16, height >= 16, width % 16 == 0, height % 16 == 0, width <= 4096, height <= 4096 else { return nil }
    return (width / 16, height / 16)
  }

  /// `profile_tier_level( 1, 0 )` (clause 7.3.3): Main, level 3.1 (so up to 1280 by 720 at the rates these streams have).
  static func profileTierLevel(_ w: inout StreamBitWriter) {
    w.bits(0, 2)  // general_profile_space
    w.bit(0)  // general_tier_flag
    w.bits(1, 5)  // general_profile_idc: Main
    w.bits(0x6000_0000, 32)  // general_profile_compatibility_flag: Main and Main 10
    w.bit(1)  // general_progressive_source_flag
    w.bit(0)  // general_interlaced_source_flag
    w.bit(0)  // general_non_packed_constraint_flag
    w.bit(1)  // general_frame_only_constraint_flag
    w.bits(0, 32)  // the 43 reserved bits and general_inbld_flag (or its reserved bit): 44 bits
    w.bits(0, 12)
    w.bits(93, 8)  // general_level_idc: 3.1
  }

  /// The video, sequence and picture parameter sets, three NAL units. Nil for a size that isn't whole 16 by 16 blocks.
  public static func parameterSets(width: Int, height: Int) -> [UInt8]? {
    guard blocks(width, height) != nil else { return nil }
    var v = StreamBitWriter()
    v.bits(0, 4)  // vps_video_parameter_set_id
    v.bit(1)  // vps_base_layer_internal_flag
    v.bit(1)  // vps_base_layer_available_flag
    v.bits(0, 6)  // vps_max_layers_minus1
    v.bits(0, 3)  // vps_max_sub_layers_minus1
    v.bit(1)  // vps_temporal_id_nesting_flag
    v.bits(0xFFFF, 16)  // vps_reserved_0xffff_16bits
    profileTierLevel(&v)
    v.bit(1)  // vps_sub_layer_ordering_info_present_flag
    v.ue(1)  // vps_max_dec_pic_buffering_minus1
    v.ue(0)  // vps_max_num_reorder_pics
    v.ue(0)  // vps_max_latency_increase_plus1
    v.bits(0, 6)  // vps_max_layer_id
    v.ue(0)  // vps_num_layer_sets_minus1
    v.bit(0)  // vps_timing_info_present_flag
    v.bit(0)  // vps_extension_flag
    v.trailing()

    var s = StreamBitWriter()
    s.bits(0, 4)  // sps_video_parameter_set_id
    s.bits(0, 3)  // sps_max_sub_layers_minus1
    s.bit(1)  // sps_temporal_id_nesting_flag
    profileTierLevel(&s)
    s.ue(0)  // sps_seq_parameter_set_id
    s.ue(1)  // chroma_format_idc: 4:2:0
    s.ue(UInt32(width))  // pic_width_in_luma_samples
    s.ue(UInt32(height))  // pic_height_in_luma_samples
    s.bit(0)  // conformance_window_flag
    s.ue(0)  // bit_depth_luma_minus8
    s.ue(0)  // bit_depth_chroma_minus8
    s.ue(0)  // log2_max_pic_order_cnt_lsb_minus4: 4 bits
    s.bit(1)  // sps_sub_layer_ordering_info_present_flag
    s.ue(1)  // sps_max_dec_pic_buffering_minus1
    s.ue(0)  // sps_max_num_reorder_pics
    s.ue(0)  // sps_max_latency_increase_plus1
    s.ue(1)  // log2_min_luma_coding_block_size_minus3: 16
    s.ue(0)  // log2_diff_max_min_luma_coding_block_size: a coding tree block is one coding block
    s.ue(0)  // log2_min_luma_transform_block_size_minus2: 4
    s.ue(2)  // log2_diff_max_min_luma_transform_block_size: 16
    s.ue(0)  // max_transform_hierarchy_depth_inter
    s.ue(0)  // max_transform_hierarchy_depth_intra
    s.bit(0)  // scaling_list_enabled_flag
    s.bit(0)  // amp_enabled_flag
    s.bit(0)  // sample_adaptive_offset_enabled_flag
    s.bit(1)  // pcm_enabled_flag
    s.bits(7, 4)  // pcm_sample_bit_depth_luma_minus1: 8
    s.bits(7, 4)  // pcm_sample_bit_depth_chroma_minus1: 8
    s.ue(1)  // log2_min_pcm_luma_coding_block_size_minus3: 16
    s.ue(0)  // log2_diff_max_min_pcm_luma_coding_block_size
    s.bit(1)  // pcm_loop_filter_disabled_flag
    s.ue(1)  // num_short_term_ref_pic_sets
    s.ue(1)  // st_ref_pic_set(0): num_negative_pics
    s.ue(0)  // num_positive_pics
    s.ue(0)  // delta_poc_s0_minus1: the picture before
    s.bit(1)  // used_by_curr_pic_s0_flag
    s.bit(0)  // long_term_ref_pics_present_flag
    s.bit(0)  // sps_temporal_mvp_enabled_flag
    s.bit(0)  // strong_intra_smoothing_enabled_flag
    s.bit(0)  // vui_parameters_present_flag
    s.bit(0)  // sps_extension_present_flag
    s.trailing()

    var p = StreamBitWriter()
    p.ue(0)  // pps_pic_parameter_set_id
    p.ue(0)  // pps_seq_parameter_set_id
    p.bit(0)  // dependent_slice_segments_enabled_flag
    p.bit(0)  // output_flag_present_flag
    p.bits(0, 3)  // num_extra_slice_header_bits
    p.bit(0)  // sign_data_hiding_enabled_flag
    p.bit(0)  // cabac_init_present_flag
    p.ue(0)  // num_ref_idx_l0_default_active_minus1
    p.ue(0)  // num_ref_idx_l1_default_active_minus1
    p.se(0)  // init_qp_minus26
    p.bit(0)  // constrained_intra_pred_flag
    p.bit(0)  // transform_skip_enabled_flag
    p.bit(0)  // cu_qp_delta_enabled_flag
    p.se(0)  // pps_cb_qp_offset
    p.se(0)  // pps_cr_qp_offset
    p.bit(0)  // pps_slice_chroma_qp_offsets_present_flag
    p.bit(0)  // weighted_pred_flag
    p.bit(0)  // weighted_bipred_flag
    p.bit(0)  // transquant_bypass_enabled_flag
    p.bit(0)  // tiles_enabled_flag
    p.bit(0)  // entropy_coding_sync_enabled_flag
    p.bit(0)  // pps_loop_filter_across_slices_enabled_flag
    p.bit(1)  // deblocking_filter_control_present_flag
    p.bit(0)  // deblocking_filter_override_enabled_flag
    p.bit(1)  // pps_deblocking_filter_disabled_flag
    p.bit(0)  // pps_scaling_list_data_present_flag
    p.bit(0)  // lists_modification_present_flag
    p.ue(0)  // log2_parallel_merge_level_minus2
    p.bit(0)  // slice_segment_header_extension_present_flag
    p.bit(0)  // pps_extension_present_flag
    p.trailing()
    return nal(type: vps, rbsp: v.bytes) + nal(type: sps, rbsp: s.bytes) + nal(type: pps, rbsp: p.bytes)
  }

  /// The slice quantiser (the PPS's 26 and a delta of 0), which the contexts' initial states depend on.
  static let sliceQP = 26

  /// A picture as one slice segment, a NAL unit: an IDR picture (type 19) or a trailing picture (type 1) of one P slice
  /// referring to the picture before. An IDR picture's coding units are all PCM; a P picture's are PCM where
  /// `coded.pcm` says so and skipped elsewhere. `coded.frameNum` (0 to 15) is the P picture's order count. Nil for a
  /// size that isn't whole blocks or a mask of the wrong length.
  public static func picture(width: Int, height: Int, coded: PCMStream.CodedFrame) -> [UInt8]? {
    guard let b = blocks(width, height), coded.pcm.count == b.across * b.down, coded.frameNum >= 0, coded.frameNum < 16
    else { return nil }
    var h = StreamBitWriter()
    h.bit(1)  // first_slice_segment_in_pic_flag
    if coded.idr { h.bit(0) }  // no_output_of_prior_pics_flag
    h.ue(0)  // slice_pic_parameter_set_id
    h.ue(coded.idr ? 2 : 1)  // slice_type: I, or P
    if !coded.idr {
      h.bits(UInt32(coded.frameNum), 4)  // slice_pic_order_cnt_lsb
      h.bit(1)  // short_term_ref_pic_set_sps_flag
      h.bit(0)  // num_ref_idx_active_override_flag
      h.ue(4)  // five_minus_max_num_merge_cand: one candidate, so no merge_idx
    }
    h.se(0)  // slice_qp_delta
    h.bit(1)  // byte_alignment()
    h.alignZero()

    // Contexts at the slice's start (9.3.2.2): initType 0 for an I slice, 1 for a P slice with no cabac_init_flag.
    var skip = [CabacEncoder.Context](repeating: .init(initValue: 197, qp: sliceQP), count: 3)
    skip[1] = .init(initValue: 185, qp: sliceQP)
    skip[2] = .init(initValue: 201, qp: sliceQP)
    var predMode = CabacEncoder.Context(initValue: 149, qp: sliceQP)
    var partMode = CabacEncoder.Context(initValue: coded.idr ? 184 : 154, qp: sliceQP)
    var cabac = CabacEncoder()
    var skipped = [Bool](repeating: false, count: b.across * b.down)
    let content = coded.content
    for index in 0..<(b.across * b.down) {
      let bx = index % b.across, by = index / b.across
      let last = index == b.across * b.down - 1
      if !coded.idr {
        // cu_skip_flag's context: how many of the left and upper blocks are skipped (9.3.4.2.2).
        let inc = (bx > 0 && skipped[index - 1] ? 1 : 0) + (by > 0 && skipped[index - b.across] ? 1 : 0)
        let isPCM = coded.pcm[index]
        cabac.encode(isPCM ? 0 : 1, &skip[inc])
        if !isPCM {
          skipped[index] = true
          cabac.encodeTerminate(last ? 1 : 0)  // end_of_slice_segment_flag
          continue
        }
        cabac.encode(1, &predMode)  // pred_mode_flag: MODE_INTRA
      }
      cabac.encode(1, &partMode)  // part_mode: PART_2Nx2N
      cabac.encodeTerminate(1)  // pcm_flag
      var samples: [UInt8] = []
      samples.reserveCapacity(384)
      for y in 0..<16 { for x in 0..<16 { samples.append(PCMStream.luma(frame: content, x: bx * 16 + x, y: by * 16 + y)) } }
      for y in 0..<8 { for x in 0..<8 { samples.append(PCMStream.cb(frame: content, x: bx * 8 + x, y: by * 8 + y)) } }
      for y in 0..<8 { for x in 0..<8 { samples.append(PCMStream.cr(frame: content, x: bx * 8 + x, y: by * 8 + y)) } }
      cabac.writeAligned(samples)
      cabac.restart()
      cabac.encodeTerminate(last ? 1 : 0)  // end_of_slice_segment_flag
    }
    cabac.alignZero()
    return nal(type: coded.idr ? idrWRADL : trailR, rbsp: h.bytes + cabac.out.bytes)
  }

  /// The access unit of `coded`: the first carries the parameter sets.
  public static func accessUnit(width: Int, height: Int, coded: PCMStream.CodedFrame, first: Bool) -> [UInt8]? {
    guard let pic = picture(width: width, height: height, coded: coded) else { return nil }
    if first, let sets = parameterSets(width: width, height: height) { return sets + pic }
    return pic
  }
}
