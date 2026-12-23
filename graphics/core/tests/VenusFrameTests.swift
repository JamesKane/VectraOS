// SPDX-License-Identifier: BSD-3-Clause

// A window's frame under Venus: a device that can export nothing and has a Memory for the CPU's copy gives a frame that is
// copied once for each present, and no other device's frame is.

import GPUCore
import Testing

final class CopySpy: VenusFrameCopy, @unchecked Sendable {
  let bytes: Int
  var copies = 0
  init(_ bytes: Int) { self.bytes = bytes }
  func handle() -> UInt64? { 77 }
  func copy(from frame: UnsafeRawPointer) { copies += 1 }
}

private let usage: ImageUsage = .renderTarget

@Test func aVenusFrameIsCopiedByTheCPU() throws {
  let device = FakeDevice()
  device.exports = false
  var spy: CopySpy?
  device.venus = { bytes in
    spy = CopySpy(bytes)
    return spy
  }
  let frame = try device.makePresentImage(format: .bgra8, width: 16, height: 8, usage: usage)
  #expect(!frame.isDirect && frame.stridePixels == 16)
  #expect(frame.exportHandle(device) == 77)
  #expect(spy?.bytes == 16 * 8 * 4 && spy?.copies == 0)
  #expect(frame.copyForVenus())
  #expect(spy?.copies == 1)
}

@Test func aFrameTheDeviceSharesIsNeverCopied() throws {
  let device = FakeDevice()
  var asked = false
  device.venus = { bytes in
    asked = true
    return CopySpy(bytes)
  }
  let frame = try device.makePresentImage(format: .bgra8, width: 16, height: 8, usage: usage)
  #expect(!frame.copyForVenus() && !asked)
}

@Test func aDirectDeviceNeverComesToTheCopy() throws {
  let device = FakeDevice()
  device.limits.features.presentDirect = true
  device.exports = false
  var asked = false
  device.venus = { bytes in
    asked = true
    return CopySpy(bytes)
  }
  #expect(throws: GPUError.self) { _ = try device.makePresentImage(format: .bgra8, width: 16, height: 8, usage: usage) }
  #expect(!asked)
}

@Test func aDeviceThatSharesNothingRefusesTheFrame() {
  let device = FakeDevice()
  device.exports = false
  #expect(throws: GPUError.self) { _ = try device.makePresentImage(format: .bgra8, width: 16, height: 8, usage: usage) }
}
