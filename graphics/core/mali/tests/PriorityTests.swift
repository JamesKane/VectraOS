// SPDX-License-Identifier: BSD-3-Clause

// The core's Mali backend and queue priorities (D198): a device's one group is made at the priority asked for, a priority
// the context lacks is refused with the not-permitted error and changes nothing, and a device with no right has low and
// medium. State only: which priority the group was made at, which the device reports, which it refuses.

import GPUCore
import MaliFakeTransport
import Testing

@testable import GPUCoreMali

@Suite struct PriorityTests {
  /// A device whose context may have the priorities in `granted` (bit p: priority p), and a draw to make its group.
  private func make(granted: UInt32) throws -> (MaliDevice, FakeTransport) {
    let t = FakeTransport()
    t.grantedPriorities = granted
    let gpu = try MaliDevice(transport: t)
    gpu.spinsForCompletion = false
    return (gpu, t)
  }

  /// Work that makes the group: a copy of an upload into an image.
  private func work(_ gpu: MaliDevice) throws {
    let image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 3, height: 2, usage: .copySource | .copyDestination))
    let up = try gpu.allocate(.upload, bytes: 24)
    var list = GPUCommandList()
    list.copy(up, to: image)
    try gpu.run(list, signal: 1)
  }

  @Test func aDeviceRunsAtMediumUntilItAsksForAnother() throws {
    let (gpu, t) = try make(granted: 0b0011)
    #expect(gpu.priority == .medium)
    #expect(gpu.grantedPriorities == [.low, .medium])
    try work(gpu)
    #expect(!t.groupPriorities.isEmpty && t.groupPriorities.values.allSatisfy { $0 == 1 })
  }

  @Test func theGroupIsMadeAtThePriorityTheDeviceAskedFor() throws {
    let (gpu, t) = try make(granted: 0b1111)
    #expect(gpu.grantedPriorities == [.low, .medium, .high, .realtime])
    try gpu.requestPriority(.realtime)
    #expect(gpu.priority == .realtime)
    try work(gpu)
    #expect(!t.groupPriorities.isEmpty && t.groupPriorities.values.allSatisfy { $0 == 3 })
  }

  @Test func lowIsAllowedWithoutTheRight() throws {
    let (gpu, t) = try make(granted: 0b0011)
    try gpu.requestPriority(.low)
    try work(gpu)
    #expect(t.groupPriorities.values.allSatisfy { $0 == 0 })
  }

  @Test func aPriorityTheContextLacksIsRefusedAndChangesNothing() throws {
    let (gpu, t) = try make(granted: 0b0011)
    for p in [GPUPriority.high, .realtime] {
      #expect(throws: GPUError.self) { try gpu.requestPriority(p) }
      do { try gpu.requestPriority(p) } catch { #expect(error.isNotPermitted) }
    }
    #expect(gpu.priority == .medium)
    try work(gpu)
    #expect(t.groupPriorities.values.allSatisfy { $0 == 1 })
  }

  @Test func theTransportRefusesWhatTheDeviceDidNotCatch() throws {
    // The driver checks the right when the group is made, whatever the client believes of its context.
    let t = FakeTransport()
    t.grantedPriorities = 0b0011
    #expect(throws: GPUError.self) { _ = try t.createGroup(vm: 1, ringSizes: [4096], priority: 3) }
    do { _ = try t.createGroup(vm: 1, ringSizes: [4096], priority: 2) } catch { #expect(error.isNotPermitted) }
  }

  @Test func theChoiceIsBeforeTheFirstSubmitAndAskingForWhatItHasIsFine() throws {
    let (gpu, _) = try make(granted: 0b1111)
    try gpu.requestPriority(.medium)
    try work(gpu)
    try gpu.requestPriority(.medium)
    #expect(throws: GPUError.self) { try gpu.requestPriority(.realtime) }
    #expect(gpu.priority == .medium)
  }
}
