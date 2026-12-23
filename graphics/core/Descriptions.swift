// SPDX-License-Identifier: BSD-3-Clause

// What messages call the core's values: Embedded Swift prints an enum only by a description of its own.

extension ASTCBlock: CustomStringConvertible {
  /// `8x5`: its width and height.
  public var description: String { "\(width)x\(height)" }
}

extension PixelFormat: CustomStringConvertible {
  /// The case's name; an ASTC format's has its block's size.
  public var description: String {
    switch self {
    case .astc(let b): "astc\(b)"
    case .astcSRGB(let b): "astcSRGB\(b)"
    case .r8: "r8"
    case .r8snorm: "r8snorm"
    case .r8uint: "r8uint"
    case .r8sint: "r8sint"
    case .rg8: "rg8"
    case .rg8snorm: "rg8snorm"
    case .rg8uint: "rg8uint"
    case .rg8sint: "rg8sint"
    case .rgba8: "rgba8"
    case .rgba8snorm: "rgba8snorm"
    case .rgba8uint: "rgba8uint"
    case .rgba8sint: "rgba8sint"
    case .rgba8srgb: "rgba8srgb"
    case .bgra8: "bgra8"
    case .bgra8srgb: "bgra8srgb"
    case .r16float: "r16float"
    case .r16uint: "r16uint"
    case .r16sint: "r16sint"
    case .rg16float: "rg16float"
    case .rg16uint: "rg16uint"
    case .rg16sint: "rg16sint"
    case .rgba16float: "rgba16float"
    case .rgba16uint: "rgba16uint"
    case .rgba16sint: "rgba16sint"
    case .rgba16unorm: "rgba16unorm"
    case .rgba16snorm: "rgba16snorm"
    case .rgba16uscaled: "rgba16uscaled"
    case .rgba16sscaled: "rgba16sscaled"
    case .r32float: "r32float"
    case .r32uint: "r32uint"
    case .r32sint: "r32sint"
    case .rg32float: "rg32float"
    case .rg32uint: "rg32uint"
    case .rg32sint: "rg32sint"
    case .rgba32float: "rgba32float"
    case .rgba32uint: "rgba32uint"
    case .rgba32sint: "rgba32sint"
    case .rgb10a2unorm: "rgb10a2unorm"
    case .rgb10a2uint: "rgb10a2uint"
    case .rgb10a2sint: "rgb10a2sint"
    case .rg11b10float: "rg11b10float"
    case .rgb9e5: "rgb9e5"
    case .r5g6b5: "r5g6b5"
    case .b5g6r5: "b5g6r5"
    case .r4g4b4a4: "r4g4b4a4"
    case .b4g4r4a4: "b4g4r4a4"
    case .a4r4g4b4: "a4r4g4b4"
    case .a4b4g4r4: "a4b4g4r4"
    case .r5g5b5a1: "r5g5b5a1"
    case .b5g5r5a1: "b5g5r5a1"
    case .a1r5g5b5: "a1r5g5b5"
    case .a1b5g5r5: "a1b5g5r5"
    case .depth16: "depth16"
    case .depth32f: "depth32f"
    case .depth24stencil8: "depth24stencil8"
    case .depth32fstencil8: "depth32fstencil8"
    case .stencil8: "stencil8"
    case .etc2rgb8: "etc2rgb8"
    case .etc2rgb8srgb: "etc2rgb8srgb"
    case .etc2rgb8a1: "etc2rgb8a1"
    case .etc2rgb8a1srgb: "etc2rgb8a1srgb"
    case .etc2rgba8: "etc2rgba8"
    case .etc2rgba8srgb: "etc2rgba8srgb"
    case .eacR11: "eacR11"
    case .eacR11snorm: "eacR11snorm"
    case .eacRG11: "eacRG11"
    case .eacRG11snorm: "eacRG11snorm"
    case .bc1rgb: "bc1rgb"
    case .bc1rgbsrgb: "bc1rgbsrgb"
    case .bc1rgba: "bc1rgba"
    case .bc1rgbasrgb: "bc1rgbasrgb"
    case .bc2: "bc2"
    case .bc2srgb: "bc2srgb"
    case .bc3: "bc3"
    case .bc3srgb: "bc3srgb"
    case .bc4: "bc4"
    case .bc4snorm: "bc4snorm"
    case .bc5: "bc5"
    case .bc5snorm: "bc5snorm"
    case .bc6hufloat: "bc6hufloat"
    case .bc6hsfloat: "bc6hsfloat"
    case .bc7: "bc7"
    case .bc7srgb: "bc7srgb"
    }
  }
}

extension MemoryIntent: CustomStringConvertible {
  public var description: String {
    switch self {
    case .upload: "upload"
    case .device: "device"
    case .readback: "readback"
    case .shared: "shared"
    }
  }
}

extension GPUPriority: CustomStringConvertible {
  public var description: String {
    switch self {
    case .low: "low"
    case .medium: "medium"
    case .high: "high"
    case .realtime: "realtime"
    }
  }
}

extension GPUError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .unsupported(let what): "unsupported: " + what
    case .invalid(let what): "invalid: " + what
    case .outOfMemory(let what): "out of memory: " + what
    case .failed(let call, let code): call + " failed (\(code))"
    case .noDevice(let why): "no device: " + why
    case .noLoader: "no Vulkan loader"
    case .lost: "the GPU was lost"
    }
  }
}

extension LogicOp: CustomStringConvertible {
  public var description: String {
    switch self {
    case .clear: "clear"
    case .and: "and"
    case .andReverse: "andReverse"
    case .copy: "copy"
    case .andInverted: "andInverted"
    case .noop: "noop"
    case .xor: "xor"
    case .or: "or"
    case .nor: "nor"
    case .equivalent: "equivalent"
    case .invert: "invert"
    case .orReverse: "orReverse"
    case .copyInverted: "copyInverted"
    case .orInverted: "orInverted"
    case .nand: "nand"
    case .set: "set"
    }
  }
}
