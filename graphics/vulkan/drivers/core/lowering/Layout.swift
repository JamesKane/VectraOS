// SPDX-License-Identifier: BSD-3-Clause

// The Vulkan layer's lowering (D174 step 5): what a Vulkan program's SPIR-V
// is rewritten against. Vulkan's descriptor sets, push constants and vertex
// input become reads through the core's one root pointer and its heap, so
// the core's pipelines take the result unchanged on every GPU. This file is
// the ABI the driver (graphics/vulkan/drivers/core) and the lowering share:
// the root block, the set records and the layouts that place them.

/// The root block the core's root pointer points at, one per draw or dispatch.
public enum RootBlock {
  /// `u64 set[4]`: each bound set record's GPU address, 0 where none is bound.
  public static let setsOffset = 0
  public static let maxSets = 4
  /// `u64 vertexBuffer[8]`: each bound vertex buffer's address plus its offset, for bindings 0 to 7; bindings 8 to 15 follow the
  /// dynamic offsets (`vertexBuffersHighOffset`), so what was placed before stays where it was.
  public static let vertexBuffersOffset = 32
  public static let maxVertexBuffers = 8
  public static let vertexBuffersHighOffset = 288
  /// The vertex bindings a pipeline may have: the Vulkan limit `maxVertexInputBindings`.
  public static let maxVertexInputBindings = 16
  /// Where binding `i`'s address is.
  public static func vertexBufferOffset(_ i: Int) -> Int { i < maxVertexBuffers ? vertexBuffersOffset + 8 * i : vertexBuffersHighOffset + 8 * (i - maxVertexBuffers) }
  /// The push constants' bytes.
  public static let pushConstantsOffset = 96
  public static let maxPushConstantBytes = 128
  /// `u32 dynamicOffset[16]`: the dynamic offsets of the bound sets, as the pipeline layout orders them (by set, then
  /// by binding, then by element), each added to its buffer descriptor's address by the shader. Where the offsets
  /// live, and not in a copy of the set records, is the choice made in D174 (step 5, the design, part 2):
  ///   - the root block is written for every draw anyway, so a draw's dynamic offsets cost 64 bytes beside it,
  ///     where a copy of each dynamic set's record would cost its whole size (and a descriptor update between the
  ///     copy and the work would be lost, where Vulkan has the record read when the work runs);
  ///   - the set records stay what vkUpdateDescriptorSets wrote, so descriptor buffers (which hand the application
  ///     the record itself) and ordinary sets are one format;
  ///   - the existing offsets of the root block do not move: the region is appended after the push constants.
  /// The shader reads one 4-byte word and one 8-byte add for each dynamic descriptor it uses.
  /// 16 is above what Vulkan requires (8 uniform and 4 storage dynamic buffers per pipeline layout).
  public static let dynamicOffsetsOffset = 224
  public static let maxDynamicOffsets = 16
  public static let size = 352
  /// What a device made with robustBufferAccess adds after the root block (a lowering made with `robustBuffers` reads
  /// them, and the device writes a root block of `robustSize` bytes): `u64 scratch`, the address of the device's
  /// scratch memory (`scratchBytes` of zeros that a shader only reads, then `scratchBytes` it may write: where an
  /// access past a buffer's range is sent), and `u64 vertexBufferRange[16]`, the bytes each bound vertex buffer has
  /// from its address.
  public static let scratchOffset = 352
  public static let vertexBufferRangesOffset = 360
  public static let robustSize = 488
  /// `u32 vertexStride[16]`, at the same place whether the device is robust or not: the strides of the vertex bindings a pipeline
  /// leaves to commands (vkCmdBindVertexBuffers2). A root block for such a pipeline is `strideSize` bytes.
  public static let vertexStridesOffset = 488
  public static let strideSize = 552
  /// `u32 dispatchBase[3]`, at the same place whether the device is robust or not: the first workgroup of a dispatch, which a
  /// compute pipeline made for dispatch from a base (`LoweringLayout.dispatchBase`) adds to WorkgroupId, and its invocations'
  /// worth (the base times the workgroup's size) to GlobalInvocationId. A root block for such a pipeline is `dispatchBaseSize`
  /// bytes, the base zero for a dispatch that has none.
  public static let dispatchBaseOffset = 552
  public static let dispatchBaseSize = 564
  public static let scratchBytes = 16384
}

/// What a descriptor is. Every descriptor is `descriptorSize` bytes in its set record:
/// - a buffer: `u64 address, u64 range`;
/// - a sampled image, a sampler or a storage image: `u32 slot` (its heap slot);
/// - a combined image sampler: `u32 textureSlot, u32 samplerSlot`;
/// - a uniform texel buffer or a storage texel buffer: `u32 slot` (its slot in the heap's array of that kind: bindings 3 and 4);
/// - an input attachment: `u32 slot` (the heap texture slot of the attachment's view, read by a fetch at the fragment's position).
public enum DescriptorKind: Sendable, Equatable {
  case uniformBuffer, storageBuffer, sampledImage, sampler, combinedImageSampler, storageImage
  // Added after the first six; the cases before keep their places.
  case uniformTexelBuffer, storageTexelBuffer, inputAttachment
}

public let descriptorSize = 16

public struct DescriptorBinding: Sendable, Equatable {
  public var binding: UInt32
  public var kind: DescriptorKind
  /// Elements in the binding's array (1 for one descriptor).
  public var count: UInt32
  /// A dynamic uniform or storage buffer: each element's address gets one of the root block's dynamic offsets added
  /// (RootBlock.dynamicOffsetsOffset). The record is the same as for a plain buffer.
  public var dynamic: Bool
  /// An inline uniform block: a uniform buffer of one descriptor (`count` 1) whose data is in the set record, right after the
  /// descriptor, this many bytes of it (a multiple of 4). The descriptor's address is the data's, set when the set is made, so the
  /// shader reads it as it does any uniform buffer.
  public var inlineBytes: Int
  public init(binding: UInt32, kind: DescriptorKind, count: UInt32 = 1, dynamic: Bool = false, inlineBytes: Int = 0) {
    self.binding = binding
    self.kind = kind
    self.count = count
    self.dynamic = dynamic
    self.inlineBytes = inlineBytes
  }
}

/// A set's bindings, each placed at its byte offset in the set record, in binding order.
public struct SetLayout: Sendable, Equatable {
  public private(set) var bindings: [DescriptorBinding] = []
  public private(set) var offsets: [UInt32] = []
  /// The record's size in bytes.
  public private(set) var size: Int = 0
  /// The dynamic descriptors the set has (each element of a dynamic binding counts): its share of the dynamic offsets.
  public private(set) var dynamicCount: Int = 0
  private var dynamicStarts: [Int] = []

  public init(bindings: [DescriptorBinding]) {
    let sorted = bindings.sorted { $0.binding < $1.binding }
    var at = 0
    for b in sorted {
      self.bindings.append(b)
      offsets.append(UInt32(at))
      dynamicStarts.append(dynamicCount)
      if b.dynamic { dynamicCount += Int(b.count) }
      at += Int(b.count) * descriptorSize + (b.inlineBytes + descriptorSize - 1) / descriptorSize * descriptorSize
    }
    size = at
  }

  /// The index, among the set's dynamic offsets, of the first element of dynamic binding `binding`; nil for any other.
  public func dynamicIndex(_ binding: UInt32) -> Int? {
    for i in bindings.indices where bindings[i].binding == binding { return bindings[i].dynamic ? dynamicStarts[i] : nil }
    return nil
  }

  /// Binding `binding`'s offset and description, or nil where the set has no such binding.
  public func find(_ binding: UInt32) -> (offset: UInt32, binding: DescriptorBinding)? {
    for i in bindings.indices where bindings[i].binding == binding { return (offsets[i], bindings[i]) }
    return nil
  }
}

/// How a byte of a vertex attribute becomes a component.
public enum ByteMode: Sendable, Equatable { case unorm, snorm, uscaled, sscaled, uint, sint }

/// A vertex attribute's format, as the shader converts it from the buffer's words.
public enum VertexFormat: Sendable, Equatable {
  case r32Float, rg32Float, rgb32Float, rgba32Float
  case r32Uint, rg32Uint, rgb32Uint, rgba32Uint
  case r32Sint, rg32Sint, rgb32Sint, rgba32Sint
  /// Four bytes to four floats in [0, 1].
  case rgba8Unorm
  /// Two bytes, or one, to floats in [0, 1] (the missing components are 0 and 1, as for every format).
  case rg8Unorm, r8Unorm
  /// One to four bytes, each component one byte, converted as `mode` says (the other 8-bit formats).
  case byteComponents(Int, ByteMode)
  public var bytes: Int {
    switch self {
    case .byteComponents(let n, _): n
    case .r32Float, .r32Uint, .r32Sint, .rgba8Unorm: 4
    case .rg8Unorm: 2
    case .r8Unorm: 1
    case .rg32Float, .rg32Uint, .rg32Sint: 8
    case .rgb32Float, .rgb32Uint, .rgb32Sint: 12
    case .rgba32Float, .rgba32Uint, .rgba32Sint: 16
    }
  }
}

public struct VertexBinding: Sendable, Equatable {
  public var binding: UInt32
  public var stride: UInt32
  public var perInstance: Bool
  /// The stride is the root block's (`RootBlock.vertexStridesOffset`), not `stride`: a pipeline that leaves it to commands.
  public var dynamicStride: Bool
  public init(binding: UInt32, stride: UInt32, perInstance: Bool = false, dynamicStride: Bool = false) {
    self.binding = binding
    self.stride = stride
    self.perInstance = perInstance
    self.dynamicStride = dynamicStride
  }
}

public struct VertexAttribute: Sendable, Equatable {
  public var location: UInt32
  public var binding: UInt32
  public var format: VertexFormat
  public var offset: UInt32
  public init(location: UInt32, binding: UInt32, format: VertexFormat, offset: UInt32) {
    self.location = location
    self.binding = binding
    self.format = format
    self.offset = offset
  }
}

/// What a pipeline's stages are lowered against: its pipeline layout's sets and push constants, and for the vertex
/// stage, its vertex input.
public struct LoweringLayout: Sendable, Equatable {
  /// Set `i`'s layout, nil where the pipeline layout has none.
  public var sets: [SetLayout?]
  public var pushConstantBytes: Int
  public var vertexBindings: [VertexBinding]
  public var vertexAttributes: [VertexAttribute]
  /// Every access to a buffer is bounded by its descriptor's range, and every vertex fetch by its buffer's (the device
  /// was made with robustBufferAccess): a read past it is zero, a write or atomic past it lands in scratch memory.
  public var robustBuffers = false
  /// Every fetch of a sampled image or a texel buffer, and every read of a storage texel buffer, is checked against the
  /// image's size (the device was made with robustImageAccess): a coordinate or level outside it reads zeros. The other
  /// accesses to a storage image are the hardware's, which reads (0, 0, 0, 1) and drops a write there.
  public var robustImages = false
  /// A compute stage whose workgroups are numbered from the dispatch's base (the pipeline was made with the dispatch-base flag):
  /// WorkgroupId and GlobalInvocationId are read as the hardware's plus the root block's `dispatchBase`.
  public var dispatchBase = false
  /// The pipeline draws into several views (a view mask): an input attachment is read at the fragment's own view's layer.
  public var multiview = false
  /// The index, among the pipeline layout's dynamic offsets (RootBlock.dynamicOffsetsOffset), of set `set`'s first.
  public func dynamicBase(set: Int) -> Int {
    var n = 0
    for i in 0..<min(set, sets.count) { n += sets[i]?.dynamicCount ?? 0 }
    return n
  }

  public init(sets: [SetLayout?] = [], pushConstantBytes: Int = 0, vertexBindings: [VertexBinding] = [],
              vertexAttributes: [VertexAttribute] = []) {
    self.sets = sets
    self.pushConstantBytes = pushConstantBytes
    self.vertexBindings = vertexBindings
    self.vertexAttributes = vertexAttributes
  }
}

public enum ShaderStage: Sendable, Equatable { case vertex, fragment, compute, geometry, tessellationControl, tessellationEvaluation }

/// Why a program couldn't be lowered: the words name what it uses.
public enum LoweringError: Error, Equatable, Sendable {
  /// The program uses something the layer leaves out (a 3D image, an input attachment...).
  case unsupported(String)
  /// The program and the layout disagree (a binding the layout has no entry for, a location with no attribute).
  case invalid(String)
  /// The words aren't SPIR-V the reader takes.
  case malformed(String)
}
