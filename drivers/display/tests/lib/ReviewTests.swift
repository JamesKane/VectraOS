// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md): each fails while its finding stands.

import DisplayDevice
import IPC
import Testing

/// A block with its checksum set.
private func sealed(_ block: [UInt8]) -> [UInt8] {
  var b = block
  b[127] = 0 &- b[0..<127].reduce(0, &+)
  return b
}

private func baseBlock(extensions: UInt8, descriptors: [[UInt8]] = []) -> [UInt8] {
  var b = [UInt8](repeating: 0, count: 128)
  b[0..<8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0]
  for i in 38..<54 { b[i] = 1 }  // no standard timings
  for (n, d) in descriptors.enumerated() { b[(54 + n * 18)..<(72 + n * 18)] = d[...] }
  b[126] = extensions
  return sealed(b)
}

/// A CTA extension whose data blocks say they end past the block: a monitor's bytes.
@Test func aCTABlockThatOverstatesItsDataDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    var cta = [UInt8](repeating: 0, count: 128)
    cta[0] = 0x02
    cta[1] = 3
    cta[2] = 0xFF  // detailed timings at 255: past the block's end
    _ = EDID.modes(baseBlock(extensions: 1) + sealed(cta))
  }
}

/// A 1080-line detailed timing, interlaced or not.
private func dtd(clock10kHz: Int, width: Int, height: Int, interlaced: Bool) -> [UInt8] {
  var d = [UInt8](repeating: 0, count: 18)
  d[0] = UInt8(clock10kHz & 0xFF)
  d[1] = UInt8(clock10kHz >> 8)
  d[2] = UInt8(width & 0xFF)
  d[3] = 0x18  // horizontal blanking 280
  d[4] = UInt8((width >> 8) << 4 | 1)
  d[5] = UInt8(height & 0xFF)
  d[6] = 45
  d[7] = UInt8((height >> 8) << 4)
  d[8] = 88
  d[9] = 44
  d[10] = (4 << 4) | 5
  d[17] = 0x18 | (interlaced ? 0x80 : 0)
  return d
}

/// `preferred` (status's) and `modes().first` (the mode set) name the same mode.
@Test func thePreferredModeIsTheFirstOfTheModes() {
  let bytes = baseBlock(extensions: 0, descriptors: [
    dtd(clock10kHz: 7425, width: 1920, height: 540, interlaced: true),
    dtd(clock10kHz: 14850, width: 1920, height: 1080, interlaced: false),
  ])
  let preferred = EDID(bytes)?.preferred
  let first = EDID.modes(bytes).first
  #expect(preferred?.width == first.map { Int($0.hActive) })
  #expect(preferred?.height == first.map { Int($0.vActive) })
}

/// Damage past the image, or so large its edge wraps, is clipped to it.
@Test func damageIsClippedToTheImage() {
  func area(_ x: UInt32, _ y: UInt32, _ w: UInt32, _ h: UInt32) -> DisplayDeviceIPC.Area {
    DisplayDeviceIPC.Area(x: x, y: y, width: w, height: h)
  }
  let rows = damagedRows([area(0, 1, 1, .max)], width: 100, height: 50)
  #expect(rows?.top == 1 && rows?.bottom == 50)
  #expect(damagedRows([area(0, .max, 1, 2), area(.max, 0, 2, 2)], width: 100, height: 50) == nil)
  #expect(damagedRows([], width: 100, height: 50)?.bottom == 50)
}

/// A commit that didn't latch leaves the engine reading either buffer.
@Test func aMissedLatchKeepsBothBuffersPinned() {
  var reading = Reading(0)
  reading.latched(1, done: true)
  reading.latched(2, done: false)
  #expect(reading.mayRead(1) && reading.mayRead(2) && !reading.mayRead(0))
  reading.latched(2, done: true)
  #expect(!reading.mayRead(1) && reading.mayRead(2))
  reading.stopped()
  #expect(!reading.mayRead(2))
}

/// A driver that records what its sessions let through.
private final class FakeEngine: DisplayEngine, @unchecked Sendable {
  var holders = Holders(2)
  var next: UInt32 = 1
  var calls: [String] = []
  var attached: [UInt32] = []

  func outputs() -> [DisplayDeviceIPC.Output] { [] }
  func edid(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [UInt8] { [] }
  func modes(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> [DisplayDeviceIPC.Mode] { [] }
  func latched(output: UInt32) throws(DisplayDeviceIPC.DisplayError) -> Int64 { 0 }
  func makeImage(width: UInt32, height: UInt32) throws(DisplayDeviceIPC.DisplayError) -> DisplayDeviceIPC.Image {
    defer { next += 1 }
    attached.append(next)
    return DisplayDeviceIPC.Image(id: next, memory: Handle(raw: 0), rowBytes: imageRowBytes(width: width))
  }
  func detach(image: UInt32) { attached.removeAll { $0 == image } }
  func setMode(output: UInt32, mode: DisplayDeviceIPC.Mode) throws(DisplayDeviceIPC.DisplayError) { calls.append("mode") }
  func show(output: UInt32, image: UInt32) throws(DisplayDeviceIPC.DisplayError) { calls.append("show \(image)") }
  func flush(image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) { calls.append("flush") }
  func present(output: UInt32, image: UInt32, damage: [DisplayDeviceIPC.Area]) throws(DisplayDeviceIPC.DisplayError) {
    calls.append("present \(image)")
  }
}

private func refused(_ body: () throws(DisplayDeviceIPC.DisplayError) -> Void) -> DisplayDeviceIPC.DisplayError? {
  do throws(DisplayDeviceIPC.DisplayError) {
    try body()
    return nil
  } catch { return error }
}

private let mode = DisplayDeviceIPC.Mode(width: 1, height: 1, refresh: 1, clock: 1)

/// Another connection can't show, present, set a mode on a held output, or
/// touch an image; its close frees what it held and detaches its images.
@Test func anOutputAndItsImagesAreOneConnections() throws {
  let engine = FakeEngine()
  var closed: [UInt32] = []
  var owner: DisplaySession<FakeEngine>? = DisplaySession(engine) { closed.append($0) }
  let other = DisplaySession(engine)
  let mine = try owner!.makeImage(width: 1, height: 1).id
  let theirs = try other.makeImage(width: 1, height: 1).id
  // Making an image takes no output.
  #expect(!engine.holders.held(0))
  try owner!.present(output: 0, image: mine, damage: [])
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.present(output: 0, image: theirs, damage: []) }
    == .unavailable)
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.show(output: 0, image: 0) } == .unavailable)
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.setMode(output: 0, mode: mode) } == .unavailable)
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.flush(image: mine, damage: []) } == .notFound)
  // Another output is free, but the owner's image isn't the other's to show.
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.present(output: 1, image: mine, damage: []) }
    == .notFound)
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in try other.show(output: 2, image: 0) } == .notFound)
  other.detach(image: mine)
  #expect(engine.attached == [mine, theirs] && engine.calls == ["present \(mine)"])
  let client = owner!.client
  owner = nil
  #expect(engine.attached == [theirs] && closed == [client] && !engine.holders.held(0))
  try other.present(output: 0, image: theirs, damage: [])
}

/// Six images a connection, each let go making room for another; none of no size, nor of the client's own memory.
@Test func aConnectionHasSixImages() throws {
  let engine = FakeEngine()
  let one = DisplaySession(engine), other = DisplaySession(engine)
  func make(_ s: DisplaySession<FakeEngine>, _ w: UInt32, _ h: UInt32) -> DisplayDeviceIPC.DisplayError? {
    refused { () throws(DisplayDeviceIPC.DisplayError) in _ = try s.makeImage(width: w, height: h) }
  }
  #expect(make(one, 0, 1) == .invalid && make(one, 1, 0) == .invalid)
  for _ in 0..<6 { #expect(make(one, 1, 1) == nil) }
  #expect(make(one, 1, 1) == .unavailable && make(other, 1, 1) == nil)
  one.detach(image: engine.attached[0])
  #expect(make(one, 1, 1) == nil && engine.attached.count == 7)
  #expect(refused { () throws(DisplayDeviceIPC.DisplayError) in _ = try one.attach(vmo: Handle(raw: 0), width: 1, height: 1) }
    == .unavailable)
  let rows = [1, 16, 17, 1366].map { imageRowBytes(width: $0) }
  #expect(rows == [64, 64, 128, 5504])
}

@Test func anOutputThatIsNotThereIsNobodys() {
  var holders = Holders(1)
  let a = holders.newClient(), b = holders.newClient()
  let past = holders.claim(1, a), before = holders.claim(-1, a)
  #expect(!past && !before)
  let first = holders.claim(0, a), again = holders.claim(0, a), other = holders.claim(0, b)
  #expect(first && again && !other)
  holders.release(b)
  #expect(holders.held(0))
  holders.release(a)
  let after = holders.claim(0, b)
  #expect(after)
}
