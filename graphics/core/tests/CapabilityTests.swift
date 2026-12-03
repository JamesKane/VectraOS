// SPDX-License-Identifier: BSD-3-Clause

// What the core makes of a host device's limits: the sampler heap's size (4096 slots where the host allows, fewer where it
// doesn't, never below the floor) and the subgroup-size control (the host's range and features, for compute only), and what
// a pipeline may require of its subgroups. No Vulkan type: the host's numbers come in as plain values.

import Testing

@testable import GPUCore

@Suite struct SamplerHeapSizingTests {
  @Test func aHostWithRoomGivesTheFullHeap() {
    // Typical hosts: 1M samplers in a set with update-after-bind, 4000 or more samplers alive.
    let n = SamplerHeapSizing.slots(setUpdateAfterBind: 1_048_576, stageUpdateAfterBind: 1_048_576, set: 1_048_576, stage: 1_048_576,
                                    allocationCount: 4000)
    #expect(n == 4000, "maxSamplerAllocationCount 4000 is the Vulkan floor, and bounds the samplers the heap can hold")
    let roomy = SamplerHeapSizing.slots(setUpdateAfterBind: 1_048_576, stageUpdateAfterBind: 1_048_576, set: 1_048_576,
                                        stage: 1_048_576, allocationCount: 65_536)
    #expect(roomy == 4096 && roomy == SamplerHeapSizing.wanted)
  }

  @Test func theSmallestLimitWins() {
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 2000, stageUpdateAfterBind: 9000, set: 9000, stage: 9000, allocationCount: 9000) == 2000)
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 9000, stageUpdateAfterBind: 1500, set: 9000, stage: 9000, allocationCount: 9000) == 1500)
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 9000, stageUpdateAfterBind: 9000, set: 700, stage: 9000, allocationCount: 9000) == 700)
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 9000, stageUpdateAfterBind: 9000, set: 9000, stage: 300, allocationCount: 9000) == 300)
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 9000, stageUpdateAfterBind: 9000, set: 9000, stage: 9000, allocationCount: 100) == 100)
  }

  @Test func aHostThatLeftALimitZeroIsNotTakenAtItsWord() {
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 0, stageUpdateAfterBind: 0, set: 0, stage: 0, allocationCount: 0) == 4096)
  }

  @Test func theHeapNeverShrinksBelowItsFloor() {
    #expect(SamplerHeapSizing.slots(setUpdateAfterBind: 4, stageUpdateAfterBind: 4, set: 4, stage: 4, allocationCount: 4) == SamplerHeapSizing.floor)
  }
}

@Suite struct SubgroupControlTests {
  private func host(control: Bool = true, full: Bool = true, operations: Bool = true, size: UInt32 = 32, min: UInt32 = 8,
                    max: UInt32 = 64, compute: Bool = true) -> HostSubgroupControl {
    HostSubgroupControl(featureSizeControl: control, featureFullSubgroups: full, operations: operations, size: size, min: min, max: max,
                        computeIsRequirable: compute)
  }

  @Test func theHostsRangeBecomesTheCores() {
    let h = host()
    #expect(h.sizeControl && h.fullSubgroups && h.minSize == 8 && h.maxSize == 64)
  }

  @Test func withoutTheFeatureThereIsNoControl() {
    #expect(host(control: false) == HostSubgroupControl(featureSizeControl: false, featureFullSubgroups: false, operations: true,
                                                         size: 32, min: 0, max: 0, computeIsRequirable: false))
    #expect(!host(control: false, full: true).fullSubgroups, "full subgroups ride on the size control")
  }

  @Test func aHostWhoseComputeStageCantBeGivenASizeHasNoControl() {
    #expect(!host(compute: false).sizeControl)
  }

  @Test func withoutSubgroupOperationsThereIsNoControl() {
    #expect(!host(operations: false).sizeControl)
  }

  @Test func fullSubgroupsAreSeparateFromTheSize() {
    let h = host(full: false)
    #expect(h.sizeControl && !h.fullSubgroups)
  }

  @Test func anUnsaneRangeIsRefused() {
    #expect(!host(min: 0).sizeControl)
    #expect(!host(min: 64, max: 8).sizeControl)
  }
}

@Suite struct SubgroupRequirementTests {
  private func limits(control: Bool, full: Bool, size: UInt32, min: UInt32 = 0, max: UInt32 = 0) -> DeviceLimits {
    var l = DeviceLimits()
    l.features.subgroupOperations = true
    l.features.subgroupSizeControl = control
    l.features.computeFullSubgroups = full
    l.subgroupSize = size
    l.minSubgroupSize = min
    l.maxSubgroupSize = max
    return l
  }

  @Test func aDeviceWithOneSizeRequiresThatSize() {
    let l = limits(control: true, full: true, size: 16)
    #expect(l.requiredSubgroupSizes == 16...16)
    #expect(SubgroupRequirement(size: 16, fullSubgroups: true).check(limits: l) == nil)
    #expect(SubgroupRequirement(size: 32).check(limits: l) != nil)
  }

  @Test func aDeviceWithARangeTakesAnySizeInIt() {
    let l = limits(control: true, full: true, size: 32, min: 8, max: 64)
    #expect(l.requiredSubgroupSizes == 8...64)
    #expect(SubgroupRequirement(size: 8).check(limits: l) == nil)
    #expect(SubgroupRequirement(size: 64).check(limits: l) == nil)
    #expect(SubgroupRequirement(size: 4).check(limits: l) != nil)
    #expect(SubgroupRequirement(size: 128).check(limits: l) != nil)
  }

  @Test func noRequirementIsAlwaysMet() {
    #expect(SubgroupRequirement.none.isNone)
    #expect(SubgroupRequirement.none.check(limits: limits(control: false, full: false, size: 32)) == nil)
  }

  @Test func aRequirementTheDeviceLacksIsRefused() {
    let l = limits(control: false, full: false, size: 32)
    #expect(SubgroupRequirement(size: 32).check(limits: l) != nil)
    #expect(SubgroupRequirement(fullSubgroups: true).check(limits: l) != nil)
    let sizeOnly = limits(control: true, full: false, size: 32)
    #expect(SubgroupRequirement(size: 32).check(limits: sizeOnly) == nil)
    #expect(SubgroupRequirement(size: 32, fullSubgroups: true).check(limits: sizeOnly) != nil)
  }

  @Test func theDefaultPipelineMakerChecksBeforeItMakes() throws {
    let device = FakeDevice()
    let spirv = [UInt8](repeating: 0, count: 20)
    #expect(throws: GPUError.self) { try device.makeComputePipeline(spirv: spirv, specialization: [], subgroups: SubgroupRequirement(size: 7)) }
    _ = try device.makeComputePipeline(spirv: spirv, specialization: [], subgroups: .none)
  }
}
