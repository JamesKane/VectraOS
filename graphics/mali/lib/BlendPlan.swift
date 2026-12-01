// SPDX-License-Identifier: BSD-3-Clause

// The decision of valhall 09 section 9.7.1 for one render target, whole: fixed function or opaque where the blender can do
// the state, a blend shader where it can't (BlendShaderSpec.swift says what the shader computes).

extension BlendDescriptor {
  /// What a pure integer target can be given (09 section 9.7.1): the hardware's raw tile format has no blender, so the target is
  /// written Opaque (the full mask, no logic operation, and either no blending or an equation that is a replacement) or is Off
  /// (an empty mask); anything else needs a blend shader, which this driver makes only for the 8-bit unorm and sRGB targets.
  /// nil where it can be given one, else why not.
  public static func integerRefusal(_ state: BlendState) -> String? {
    if state.writeMask & 0xF == 0 { return nil }
    if state.logicOperation { return "a logic operation on an integer colour attachment (09 section 9.7.1 row 2: a blend shader)" }
    if state.writeMask & 0xF != 0xF { return "a partial colour write mask on an integer colour attachment (09 section 9.4.6: a blend shader)" }
    guard state.enabled else { return nil }
    let e = state.equation
    let replaces = (e.colourOperation == .add || e.colourOperation == .subtract) && e.colourSource == .one && e.colourDestination == .zero
      && (e.alphaOperation == .add || e.alphaOperation == .subtract) && e.alphaSource == .one && e.alphaDestination == .zero
    return replaces ? nil : "blending an integer colour attachment (09 section 9.7.1 row 5: a blend shader)"
  }

  /// The descriptor of a pure integer target: Off for an empty mask, Opaque otherwise (`integerRefusal` is nil).
  public static func integerTarget(_ state: BlendState, renderTarget: Int, format: IntegerColour) -> BlendDescriptor {
    var d = BlendDescriptor(renderTarget: renderTarget, isSRGB: false, integer: format)
    if state.writeMask & 0xF == 0 { d.mode = .off }
    return d
  }

  /// The descriptor of a target by 9.7.1's procedure. A target that needs a blend shader gets a descriptor in mode Shader
  /// whose address is not set, and the spec of the shader. `firstConstant` is the constant an earlier fixed-function target
  /// of the draw used.
  public static func planned(_ state: BlendState, renderTarget: Int, isSRGB: Bool, firstConstant: UInt32? = nil)
    -> (descriptor: BlendDescriptor, shader: BlendShaderSpec?)
  {
    // Row 1: nothing to write, or a no-op logic operation on a target that is neither float nor sRGB.
    if state.writeMask & 0xF == 0 || (state.logicOp == .noop && !isSRGB) {
      var off = BlendDescriptor(renderTarget: renderTarget, isSRGB: isSRGB)
      off.mode = .off
      return (off, nil)
    }
    do throws(BlendRefusal) {
      return (try BlendDescriptor(state: state, renderTarget: renderTarget, isSRGB: isSRGB, firstConstant: firstConstant), nil)
    } catch {
      let spec = BlendShaderSpec(
        renderTarget: renderTarget, isSRGB: isSRGB, blending: state.enabled, equation: state.equation, writeMask: state.writeMask,
        logic: state.logicOp, alphaToOne: state.alphaToOne)
      return (BlendDescriptor(shader: spec), spec)
    }
  }
}
