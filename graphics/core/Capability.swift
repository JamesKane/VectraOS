// SPDX-License-Identifier: BSD-3-Clause

// Capability mapping from a host device, kept free of any Vulkan type so it is tested without a device: what a compute
// pipeline may require of its subgroups, the subgroup-size control a host offers, and the sampler heap's size on a host.

/// What a compute pipeline asks of the subgroups its shader runs in (VkPipelineShaderStageRequiredSubgroupSizeCreateInfo and the
/// full-subgroups flag). `size` 0 asks for no size.
public struct SubgroupRequirement: Equatable, Sendable {
  public var size: UInt32
  public var fullSubgroups: Bool
  public init(size: UInt32 = 0, fullSubgroups: Bool = false) {
    self.size = size
    self.fullSubgroups = fullSubgroups
  }
  public static let none = SubgroupRequirement()
  public var isNone: Bool { size == 0 && !fullSubgroups }

  /// Why `limits` can't honour the requirement, or nil where it can.
  public func check(limits: DeviceLimits) -> GPUError? {
    if size != 0 {
      guard limits.features.subgroupSizeControl else { return .unsupported("a required subgroup size") }
      let range = limits.requiredSubgroupSizes
      guard range.contains(size) else { return .invalid("subgroup size \(size) outside \(range.lowerBound)...\(range.upperBound)") }
    }
    if fullSubgroups && !limits.features.computeFullSubgroups { return .unsupported("full subgroups") }
    return nil
  }
}

/// The subgroup-size control a host device offers the core: what the device reports, cut to what the core carries (compute
/// pipelines only, so the host's required-size stages must include compute) and to devices that have subgroup operations.
public struct HostSubgroupControl: Equatable, Sendable {
  public var sizeControl = false
  public var fullSubgroups = false
  public var minSize: UInt32 = 0
  public var maxSize: UInt32 = 0

  public init(featureSizeControl: Bool, featureFullSubgroups: Bool, operations: Bool, size: UInt32, min: UInt32, max: UInt32,
              computeIsRequirable: Bool) {
    guard featureSizeControl, operations, computeIsRequirable, size > 0, min > 0, max >= min else { return }
    sizeControl = true
    fullSubgroups = featureFullSubgroups
    minSize = min
    maxSize = max
  }
}

/// The sampler heap's slot count on a host: the number wanted, cut to every limit that bounds the heap's one array of samplers
/// (the descriptor set's and a stage's, with and without update-after-bind, which the heap's layout uses) and to the number of
/// samplers the device lets exist, which one slot each can make.
public enum SamplerHeapSizing {
  /// The slots asked for: Vulkan's floor of `maxSamplerAllocationCount` (4000) rounded up, and what the Mali device's heap has.
  public static let wanted: UInt32 = 4096
  /// The least a heap is given, whatever the host says (a limit of 0 is a host that didn't fill it).
  public static let floor: UInt32 = 16

  public static func slots(setUpdateAfterBind: UInt32, stageUpdateAfterBind: UInt32, set: UInt32, stage: UInt32,
                           allocationCount: UInt32) -> UInt32 {
    var n = wanted
    for limit in [setUpdateAfterBind, stageUpdateAfterBind, set, stage, allocationCount] where limit != 0 { n = min(n, limit) }
    return max(n, floor)
  }
}
