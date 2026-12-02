// SPDX-License-Identifier: BSD-3-Clause

// The decision of valhall 09 section 9.7.1 for one render target, whole: fixed function or opaque where the blender can do
// the state, a blend shader where it can't (BlendShaderSpec.swift says what the shader computes).

extension BlendDescriptor {
  /// A pure integer target (09 sections 9.6.2, 9.7.1 and 9.12.1): the raw tile has no blender, so the target is Off where nothing is
  /// written, Opaque where every channel the format has is written with no logic operation, and a blend shader otherwise (a partial
  /// mask, which keeps the destination's other channels, or a logic operation). An equation is ignored, as integer attachments are
  /// never blended; a no-op operation writes nothing (row 1: an integer format is neither float nor sRGB); copy replaces. The
  /// descriptor of a shader has no address yet, and the spec says what the shader computes.
  public static func integerPlanned(_ state: BlendState, renderTarget: Int, format: IntegerColour)
    -> (descriptor: BlendDescriptor, shader: BlendShaderSpec?)
  {
    let full: UInt32 = (1 << UInt32(format.components)) - 1
    let mask = state.writeMask & full
    // A logic operation applies to integer and normalised formats, not to a float one: a float target is written as the mask says.
    var state = state
    if format.isFloat { state.logicOp = nil }
    let d = BlendDescriptor(renderTarget: renderTarget, isSRGB: false, integer: format)
    // Nothing written: a blend shader that stores the destination as it was (a draw that stored nothing, or a descriptor in mode Off,
    // left zeros in the pixels it covered on the board).
    if mask == 0 || state.logicOp == .noop {
      let spec = BlendShaderSpec(renderTarget: renderTarget, writeMask: 0, logic: state.logicOp, integer: format)
      return (BlendDescriptor(shader: spec), spec)
    }
    if mask == full && (state.logicOp == nil || state.logicOp == .copy) { return (d, nil) }
    let spec = BlendShaderSpec(renderTarget: renderTarget, writeMask: mask, logic: state.logicOp, integer: format)
    return (BlendDescriptor(shader: spec), spec)
  }

  /// The descriptor of a pure integer target the clears draw: Off for an empty mask, Opaque otherwise.
  public static func integerTarget(_ state: BlendState, renderTarget: Int, format: IntegerColour) -> BlendDescriptor {
    var d = BlendDescriptor(renderTarget: renderTarget, isSRGB: false, integer: format)
    if state.writeMask & 0xF == 0 { d.mode = .off }
    return d
  }

  /// The descriptor of a target by 9.7.1's procedure. A target that needs a blend shader gets a descriptor in mode Shader
  /// whose address is not set, and the spec of the shader. `firstConstant` is the constant an earlier fixed-function target
  /// of the draw used.
  public static func planned(_ state: BlendState, renderTarget: Int, isSRGB: Bool, firstConstant: UInt32? = nil, packed: PackedColour? = nil)
    -> (descriptor: BlendDescriptor, shader: BlendShaderSpec?)
  {
    // Row 1: nothing to write, or a no-op logic operation on a target that is neither float nor sRGB.
    if state.writeMask & 0xF == 0 || (state.logicOp == .noop && !isSRGB) {
      var off = BlendDescriptor(renderTarget: renderTarget, isSRGB: isSRGB, packed: packed)
      off.mode = .off
      return (off, nil)
    }
    do throws(BlendRefusal) {
      var d = try BlendDescriptor(state: state, renderTarget: renderTarget, isSRGB: isSRGB, firstConstant: firstConstant)
      d.packed = packed
      return (d, nil)
    } catch {
      let spec = BlendShaderSpec(
        renderTarget: renderTarget, isSRGB: isSRGB, blending: state.enabled, equation: state.equation, writeMask: state.writeMask,
        logic: state.logicOp, alphaToOne: state.alphaToOne, packed: packed)
      return (BlendDescriptor(shader: spec), spec)
    }
  }
}
