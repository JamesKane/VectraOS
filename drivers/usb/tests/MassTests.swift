// SPDX-License-Identifier: BSD-3-Clause

// USB mass storage as bin/xhci drives it (xhci(3)): the CBW and CSW
// encodings and their checks, the SCSI command blocks and what REQUEST
// SENSE says, and the Bulk-Only Transport's state machine run against a
// model stick that stalls, answers with phase errors and invalid
// statuses, and fails as sticks do.

import Testing
@testable import USB

enum Fault { case stallCBW, stallDataIn, stallDataOut, stallCSW, phaseError, badSignature, wrongTag, failAll }

/// A stick: an image of 512-byte sectors, the commands a disk takes, and
/// a script of faults, each used once by the first command it fits.
final class Stick: BulkTransport {
  var image: [UInt8]
  var blockSize = 512
  var writeProtected = false
  var removable = true
  var faults: [Fault] = []
  /// Sense for the next commands: each is returned once, as a check
  /// condition, before the command runs.
  var senses: [Sense] = []
  var senseForCommand: Sense?
  var forceCapacity16: UInt64?
  var log: [String] = []
  var pauses = 0
  var haltedIn = false, haltedOut = false

  var cbw: CBW?
  var dataIn: [UInt8] = []
  var status: UInt8 = 0
  var residue: UInt32 = 0
  var expectOut = false
  var csw: [UInt8] = []
  var writes = 0

  init(sectors: Int) {
    image = (0..<(sectors * 512)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
  }

  func take(_ f: Fault) -> Bool {
    guard let i = faults.firstIndex(of: f) else { return false }
    faults.remove(at: i)
    return true
  }

  var failing: Bool { faults.contains(.failAll) }

  func send(_ bytes: [UInt8]) -> BulkResult {
    if failing { return .failed }
    if haltedOut { return .stalled }
    if expectOut {
      expectOut = false
      if take(.stallDataOut) {
        haltedOut = true
        finish(status: 1, residue: UInt32(bytes.count))
        senseForCommand = Sense(key: 3, code: 0x0C, qualifier: 0)
        return .stalled
      }
      write(bytes)
      return .moved(bytes.count)
    }
    if take(.stallCBW) {
      haltedOut = true
      return .stalled
    }
    guard let c = CBW(bytes) else {
      haltedOut = true
      return .stalled
    }
    cbw = c
    command(c)
    return .moved(bytes.count)
  }

  func receive(_ count: Int) -> (BulkResult, [UInt8]) {
    if failing { return (.failed, []) }
    if haltedIn { return (.stalled, []) }
    if !dataIn.isEmpty {
      if take(.stallDataIn) {
        haltedIn = true
        dataIn = []
        finish(status: 1, residue: cbw?.dataLength ?? 0)
        senseForCommand = Sense(key: 3, code: 0x11, qualifier: 0)
        return (.stalled, [])
      }
      let n = min(count, dataIn.count)
      let out = Array(dataIn[0..<n])
      dataIn = []
      return (.moved(n), out)
    }
    if take(.stallCSW) {
      haltedIn = true
      return (.stalled, [])
    }
    var b = csw
    if take(.badSignature) { b[0] = 0 }
    if take(.wrongTag) { b[4] &+= 1 }
    if take(.phaseError) { b[12] = 2 }
    return (.moved(min(b.count, count)), Array(b.prefix(count)))
  }

  func clearHalt(in isIn: Bool) -> Bool {
    log.append(isIn ? "clear in" : "clear out")
    if failing { return false }
    if isIn { haltedIn = false } else { haltedOut = false }
    return true
  }

  func massStorageReset() -> Bool {
    log.append("reset")
    if failing { return false }
    cbw = nil
    dataIn = []
    expectOut = false
    return true
  }

  func pause(milliseconds: Int) { pauses += 1 }

  func finish(status: UInt8, residue: UInt32) {
    self.status = status
    self.residue = residue
    csw = CSW(tag: cbw?.tag ?? 0, residue: residue, status: status).bytes
  }

  func sector(_ lba: Int, _ n: Int) -> [UInt8] { Array(image[(lba * 512)..<((lba + n) * 512)]) }

  var lastLBA: UInt64 { UInt64(image.count / blockSize) - 1 }

  func command(_ c: CBW) {
    let b = c.block
    dataIn = []
    // A queued sense fails the command, except REQUEST SENSE and INQUIRY;
    // a recovered error (key 1) after the command ran.
    var injected: Sense?
    if b[0] != 0x03, b[0] != 0x12, !senses.isEmpty { injected = senses.removeFirst() }
    if let s = injected, s.key != 1 {
      senseForCommand = s
      return finish(status: 1, residue: c.dataLength)
    }
    defer {
      if let s = injected, s.key == 1 {
        senseForCommand = s
        finish(status: 1, residue: 0)
      }
    }
    switch b[0] {
    case 0x12:
      var d = [UInt8](repeating: 0x20, count: 36)
      d[0] = 0
      d[1] = removable ? 0x80 : 0
      d[4] = 31
      for (i, ch) in "VECTRA".utf8.enumerated() { d[8 + i] = ch }
      for (i, ch) in "Test Stick".utf8.enumerated() { d[16 + i] = ch }
      dataIn = Array(d.prefix(Int(c.dataLength)))
      finish(status: 0, residue: c.dataLength - UInt32(dataIn.count))
    case 0x00, 0x35:
      finish(status: 0, residue: 0)
      log.append(b[0] == 0x35 ? "sync" : "tur")
    case 0x03:
      let s = senseForCommand ?? Sense(key: 0, code: 0, qualifier: 0)
      senseForCommand = nil
      var d = [UInt8](repeating: 0, count: 18)
      d[0] = 0x70
      d[2] = s.key
      d[7] = 10
      d[12] = s.code
      d[13] = s.qualifier
      dataIn = Array(d.prefix(Int(c.dataLength)))
      finish(status: 0, residue: c.dataLength - UInt32(dataIn.count))
    case 0x25:
      var d = [UInt8](repeating: 0, count: 8)
      putBE(&d, 0, forceCapacity16 != nil ? 0xFFFF_FFFF : lastLBA, bytes: 4)
      putBE(&d, 4, UInt64(blockSize), bytes: 4)
      dataIn = d
      finish(status: 0, residue: 0)
    case 0x9E:
      var d = [UInt8](repeating: 0, count: 32)
      putBE(&d, 0, forceCapacity16 ?? lastLBA, bytes: 8)
      putBE(&d, 8, UInt64(blockSize), bytes: 4)
      dataIn = d
      finish(status: 0, residue: 0)
    case 0x1A:
      dataIn = [3, 0, writeProtected ? 0x80 : 0, 0]
      finish(status: 0, residue: 0)
    case 0x28, 0x88:
      let (lba, n) = b[0] == 0x28 ? (Int(getBE(b, 2, bytes: 4)), Int(getBE(b, 7, bytes: 2)))
        : (Int(getBE(b, 2, bytes: 8)), Int(getBE(b, 10, bytes: 4)))
      log.append("read \(lba) \(n) \(b[0] == 0x28 ? 10 : 16)")
      dataIn = sector(lba, n)
      finish(status: 0, residue: 0)
    case 0x2A, 0x8A:
      if writeProtected {
        senseForCommand = Sense(key: 7, code: 0x27, qualifier: 0)
        return finish(status: 1, residue: c.dataLength)
      }
      expectOut = true
      finish(status: 0, residue: 0)
    default:
      senseForCommand = Sense(key: 5, code: 0x20, qualifier: 0)
      finish(status: 1, residue: c.dataLength)
    }
  }

  func write(_ bytes: [UInt8]) {
    guard let b = cbw?.block else { return }
    let (lba, n) = b[0] == 0x2A ? (Int(getBE(b, 2, bytes: 4)), Int(getBE(b, 7, bytes: 2)))
      : (Int(getBE(b, 2, bytes: 8)), Int(getBE(b, 10, bytes: 4)))
    log.append("write \(lba) \(n) \(b[0] == 0x2A ? 10 : 16)")
    image.replaceSubrange((lba * 512)..<((lba + n) * 512), with: bytes)
    writes += 1
  }
}

func probed(_ stick: Stick) throws -> SCSIDisk<Stick> {
  let disk = SCSIDisk(stick)
  try disk.probe()
  return disk
}

// MARK: Wire formats

@Test func commandBlockWrappersEncodeAndDecode() throws {
  let cbw = try #require(CBW(tag: 0x1234_5678, dataLength: 512, toHost: true, block: SCSI.read10(7, 1)))
  let b = cbw.bytes
  #expect(b.count == 31)
  #expect(Array(b[0..<4]) == [0x55, 0x53, 0x42, 0x43])  // "USBC"
  #expect(Array(b[4..<8]) == [0x78, 0x56, 0x34, 0x12])
  #expect(Array(b[8..<12]) == [0, 2, 0, 0] && b[12] == 0x80 && b[13] == 0 && b[14] == 10)
  #expect(Array(b[15..<25]) == SCSI.read10(7, 1) && b[25...].allSatisfy { $0 == 0 })
  #expect(CBW(b) == cbw)
  #expect(CBW(tag: 1, dataLength: 0, toHost: false, block: []) == nil)
  #expect(CBW(tag: 1, dataLength: 0, toHost: false, block: [UInt8](repeating: 0, count: 17)) == nil)
  var bad = b
  bad[0] = 0
  #expect(CBW(bad) == nil && CBW(Array(b[0..<30])) == nil)
  bad = b
  bad[14] = 0
  #expect(CBW(bad) == nil)
  let out = CBW(tag: 2, dataLength: 4096, toHost: false, lun: 0x35, block: SCSI.write10(1, 8))
  #expect(out?.bytes[12] == 0 && out?.bytes[13] == 5)  // a LUN is four bits
}

@Test func statusWrappersAreValidAndMeaningful() throws {
  let cbw = try #require(CBW(tag: 9, dataLength: 512, toHost: true, block: SCSI.testUnitReady()))
  let csw = CSW(tag: 9, residue: 12, status: 1)
  #expect(csw.bytes.count == 13 && Array(csw.bytes[0..<4]) == [0x55, 0x53, 0x42, 0x53])  // "USBS"
  #expect(CSW(csw.bytes) == csw)
  #expect(CSW(Array(csw.bytes[0..<12])) == nil && CSW(csw.bytes + [0]) == nil)
  var wrong = csw.bytes
  wrong[3] = 0x43
  #expect(CSW(wrong) == nil)
  #expect(csw.isMeaningful(for: cbw))
  #expect(!CSW(tag: 8, residue: 0, status: 0).isMeaningful(for: cbw))  // another command's tag
  #expect(!CSW(tag: 9, residue: 513, status: 0).isMeaningful(for: cbw))  // more than was asked
  #expect(!CSW(tag: 9, residue: 0, status: 3).isMeaningful(for: cbw))  // a reserved status
  #expect(CSW(tag: 9, residue: 99999, status: 2).isMeaningful(for: cbw))  // a phase error's residue is unchecked
}

@Test func classRequestsAreSetupPackets() {
  #expect(SetupPacket.massStorageReset(interface: 2).word == 0x0000_0002_0000_FF21)
  #expect(SetupPacket.clearEndpointHalt(address: 0x81).word == 0x0000_0081_0000_0102)
}

@Test func storageInterfacesAreBulkOnlyScsi() throws {
  let config: [UInt8] = [
    9, 2, 32, 0, 1, 1, 0, 0x80, 250,
    9, 4, 0, 0, 2, 8, 6, 0x50, 0,
    7, 5, 0x81, 2, 0, 2, 0,  // bulk IN, 512 bytes
    7, 5, 0x02, 2, 0, 2, 0,  // bulk OUT
  ]
  let c = try #require(Configuration(config))
  let i = c.interfaces[0]
  #expect(i.isBulkOnlyStorage && i.bulkIn?.address == 0x81 && i.bulkOut?.address == 0x02)
  #expect(i.bulkIn?.contextIndex == 3 && i.bulkOut?.contextIndex == 4 && i.bulkIn?.maxPacket == 512)
  var uas = i
  uas.interfaceProtocol = 0x62
  var atapi = i
  atapi.subclass = 5
  #expect(!uas.isBulkOnlyStorage && !atapi.isBulkOnlyStorage)
}

@Test func bulkEndpointsHaveNoServiceInterval() throws {
  // A SuperSpeed stick: a bulk IN of 1024 bytes with its companion's burst of 15.
  let config: [UInt8] = [
    9, 2, 44, 0, 1, 1, 0, 0x80, 250,
    9, 4, 0, 0, 2, 8, 6, 0x50, 0,
    7, 5, 0x81, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0,
    7, 5, 0x02, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0,
  ]
  let i = try #require(Configuration(config)).interfaces[0]
  let e = try #require(i.bulkIn)
  #expect(e.maxPacket == 1024 && e.burst == 15)
  let out = try #require(i.bulkOut)
  #expect(EndpointRules.type(e) == 6 && EndpointRules.type(out) == 2)
  #expect(EndpointRules.esitPayload(e) == 0 && EndpointRules.interval(e, speed: .superSpeed) == 0)
  // An interrupt endpoint's payload is unchanged.
  let hid = Endpoint(address: 0x81, type: 3, maxPacket: 8, extra: 0, interval: 10)
  #expect(EndpointRules.esitPayload(hid) == 8)
}

// MARK: SCSI

@Test func commandBlocksAreSPCAndSBC() {
  #expect(SCSI.inquiry() == [0x12, 0, 0, 0, 36, 0])
  #expect(SCSI.testUnitReady() == [0, 0, 0, 0, 0, 0] && SCSI.requestSense() == [3, 0, 0, 0, 18, 0])
  #expect(SCSI.readCapacity10() == [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  #expect(SCSI.readCapacity16() == [0x9E, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 32, 0, 0])
  #expect(SCSI.read10(0x0102_0304, 0x0506) == [0x28, 0, 1, 2, 3, 4, 0, 5, 6, 0])
  #expect(SCSI.write10(1, 8) == [0x2A, 0, 0, 0, 0, 1, 0, 0, 8, 0])
  #expect(SCSI.read16(0x0102_0304_0506_0708, 0x090A_0B0C)
    == [0x88, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 0, 0])
  #expect(SCSI.write16(5, 1)[0] == 0x8A)
  #expect(SCSI.synchronizeCache10() == [0x35, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  #expect(SCSI.modeSense6() == [0x1A, 0, 0x3F, 0, 4, 0])
  // The 10-byte forms until a block or the count passes their limits.
  #expect(SCSI.read(0xFFFF_FFFF, 1)[0] == 0x28 && SCSI.read(0xFFFF_FFFF, 2)[0] == 0x88)
  #expect(SCSI.write(0, 65535)[0] == 0x2A && SCSI.write(0, 65536)[0] == 0x8A)
}

@Test func senseIsReadInBothFormats() {
  let fixed = Sense([0x70, 0, 6, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x28, 0x00, 0, 0, 0, 0])
  #expect(fixed == Sense(key: 6, code: 0x28, qualifier: 0) && fixed?.kind == .attention)
  let descriptor = Sense([0x72, 3, 0x11, 0x04, 0, 0, 0, 0])
  #expect(descriptor == Sense(key: 3, code: 0x11, qualifier: 4) && descriptor?.kind == .error)
  #expect(Sense([0x70, 0, 2]) == nil && Sense([0x41, 0, 0, 0, 0, 0, 0, 0]) == nil)
  #expect(Sense(key: 2, code: 0x3A, qualifier: 0).kind == .noMedium)
  #expect(Sense(key: 2, code: 0x04, qualifier: 1).kind == .notReady)
  #expect(Sense(key: 1, code: 0x18, qualifier: 0).kind == .ok && Sense(key: 0, code: 0, qualifier: 0).kind == .ok)
  #expect(Sense(key: 7, code: 0x27, qualifier: 0).kind == .dataProtect)
  #expect(Sense(key: 5, code: 0x20, qualifier: 0).kind == .illegalRequest)
}

// MARK: The disk

@Test func aStickIsProbed() throws {
  let stick = Stick(sectors: 2048)
  let disk = try probed(stick)
  #expect(disk.sectors == 2048 && disk.sectorSize == 512 && !disk.readOnly && disk.removable)
  #expect(disk.name == "VECTRA Test Stick")
  #expect(disk.chunkSectors == 128 && disk.bot.resets == 0)
}

@Test func largeAndBigSectorSticksAreRead() throws {
  let big = Stick(sectors: 64)
  big.forceCapacity16 = 0x2_0000_0000 - 1  // more than the 10-byte READ CAPACITY holds
  let disk = try probed(big)
  #expect(disk.sectors == 0x2_0000_0000)
  big.blockSize = 4096
  big.forceCapacity16 = 15
  let d4k = try probed(big)
  #expect(d4k.sectors == 16 && d4k.sectorSize == 4096 && d4k.chunkSectors == 16)
  big.blockSize = 520  // not a power of two
  #expect(throws: SCSIError.notSupported) { try probed(big) }
}

@Test func devicesThatAreNotDisksAreRefused() {
  let cd = Stick(sectors: 8)
  cd.faults = []
  final class Rom: BulkTransport {
    let inner: Stick
    init(_ s: Stick) { inner = s }
    func send(_ b: [UInt8]) -> BulkResult { inner.send(b) }
    func receive(_ n: Int) -> (BulkResult, [UInt8]) {
      let (r, d) = inner.receive(n)
      guard d.count == 36 else { return (r, d) }
      var e = d
      e[0] = 5  // a CD-ROM
      return (r, e)
    }
    func clearHalt(in i: Bool) -> Bool { inner.clearHalt(in: i) }
    func massStorageReset() -> Bool { inner.massStorageReset() }
    func pause(milliseconds: Int) {}
  }
  #expect(throws: SCSIError.notSupported) { try SCSIDisk(Rom(cd)).probe() }
}

@Test func blocksAreReadAndWritten() throws {
  let stick = Stick(sectors: 2048)
  let disk = try probed(stick)
  let before = stick.image
  #expect(try disk.read(sector: 10, count: 3) == Array(before[5120..<6656]))
  #expect(stick.log.last == "read 10 3 10")
  let data = (0..<1024).map { UInt8(truncatingIfNeeded: $0 ^ 0x5A) }
  try disk.write(sector: 100, data)
  #expect(stick.log.last == "write 100 2 10")
  #expect(Array(stick.image[(100 * 512)..<(102 * 512)]) == data)
  #expect(try disk.read(sector: 100, count: 2) == data)
  #expect(stick.image[0..<(100 * 512)] == before[0..<(100 * 512)])
  try disk.flush()
  #expect(stick.log.contains("sync"))
  // Past the end, nothing sent; a piece larger than a command.
  #expect(throws: SCSIError.invalid) { try disk.read(sector: 2047, count: 2) }
  #expect(throws: SCSIError.invalid) { try disk.read(sector: 0, count: disk.chunkSectors + 1) }
  #expect(throws: SCSIError.invalid) { try disk.write(sector: 0, [1, 2, 3]) }
  #expect(try disk.read(sector: 2047, count: 1).count == 512)
}

@Test func writeProtectedSticksAreReadOnly() throws {
  let stick = Stick(sectors: 64)
  stick.writeProtected = true
  let disk = try probed(stick)
  #expect(disk.readOnly)
  let sent = stick.log.count
  #expect(throws: SCSIError.protect) { try disk.write(sector: 0, [UInt8](repeating: 1, count: 512)) }
  #expect(stick.log.count == sent && stick.writes == 0)
  // A stick that says nothing of it but refuses a write with DATA PROTECT.
  let late = Stick(sectors: 64)
  let d2 = try probed(late)
  #expect(!d2.readOnly)
  late.writeProtected = true
  #expect(throws: SCSIError.protect) { try d2.write(sector: 0, [UInt8](repeating: 1, count: 512)) }
  #expect(d2.readOnly && late.writes == 0)
  #expect(try d2.read(sector: 0, count: 1).count == 512)
}

@Test func senseDecidesWhatACheckConditionMeans() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  // A unit attention is tried again; a recovered error is a success.
  stick.senses = [Sense(key: 6, code: 0x28, qualifier: 0)]
  #expect(try disk.read(sector: 1, count: 1) == stick.sector(1, 1))
  stick.senses = [Sense(key: 1, code: 0x18, qualifier: 0)]
  #expect(try disk.read(sector: 2, count: 1) == stick.sector(2, 1))
  // A medium error and an unknown command end the command.
  stick.senses = [Sense(key: 3, code: 0x11, qualifier: 0)]
  #expect(throws: SCSIError.io) { try disk.read(sector: 3, count: 1) }
  #expect(disk.lastSense == Sense(key: 3, code: 0x11, qualifier: 0))
  stick.senses = [Sense(key: 2, code: 0x3A, qualifier: 0)]
  #expect(throws: SCSIError.noMedium) { try disk.read(sector: 3, count: 1) }
  #expect(try disk.read(sector: 4, count: 1) == stick.sector(4, 1))
  // A stick without SYNCHRONIZE CACHE has nothing to flush.
  stick.senses = [Sense(key: 5, code: 0x20, qualifier: 0)]
  try disk.flush()
}

@Test func aStickNotReadyIsWaitedFor() throws {
  let stick = Stick(sectors: 64)
  stick.senses = [Sense(key: 2, code: 0x04, qualifier: 1), Sense(key: 2, code: 0x04, qualifier: 1),
                  Sense(key: 6, code: 0x29, qualifier: 0)]
  let disk = try probed(stick)
  #expect(disk.sectors == 64 && stick.pauses == 2)
  // One that never is: given up on.
  let never = Stick(sectors: 64)
  never.senses = [Sense](repeating: Sense(key: 2, code: 0x04, qualifier: 1), count: 100)
  #expect(throws: SCSIError.io) { try probed(never) }
  #expect(never.pauses == 40)
}

// MARK: The transport

@Test func aStalledDataStageIsClearedAndThenTheStatusRead() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  stick.faults = [.stallDataIn]
  #expect(throws: SCSIError.io) { try disk.read(sector: 0, count: 1) }
  #expect(stick.log.suffix(1) == ["clear in"])
  #expect(disk.bot.halts == 1 && disk.bot.resets == 0)
  #expect(!stick.haltedIn)
  #expect(try disk.read(sector: 0, count: 1) == stick.sector(0, 1))  // the pipe works again
  // A write's stalled data stage: the same, on the OUT endpoint.
  stick.faults = [.stallDataOut]
  #expect(throws: SCSIError.io) { try disk.write(sector: 5, [UInt8](repeating: 9, count: 512)) }
  #expect(stick.log.suffix(1) == ["clear out"] && stick.writes == 0)
  #expect(disk.bot.halts == 2 && disk.bot.resets == 0)
  try disk.write(sector: 5, [UInt8](repeating: 9, count: 512))
  #expect(stick.sector(5, 1) == [UInt8](repeating: 9, count: 512))
}

@Test func aStalledStatusIsClearedAndReadAgainOnce() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  stick.faults = [.stallCSW]
  #expect(try disk.read(sector: 1, count: 1) == stick.sector(1, 1))
  #expect(disk.bot.halts == 1 && disk.bot.resets == 0)
  // Twice: reset recovery, then the command run again.
  stick.faults = [.stallCSW, .stallCSW]
  stick.log = []
  #expect(try disk.read(sector: 2, count: 1) == stick.sector(2, 1))
  #expect(stick.log == ["read 2 1 10", "clear in", "reset", "clear in", "clear out", "read 2 1 10"])
  #expect(disk.bot.resets == 1)
}

@Test func phaseErrorsAndInvalidStatusesAreResetRecovery() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  for fault in [Fault.phaseError, .badSignature, .wrongTag] {
    stick.faults = [fault]
    stick.log = []
    let resets = disk.bot.resets
    #expect(try disk.read(sector: 3, count: 1) == stick.sector(3, 1))
    #expect(disk.bot.resets == resets + 1)
    #expect(stick.log == ["read 3 1 10", "reset", "clear in", "clear out", "read 3 1 10"])
  }
  #expect(disk.bot.phaseErrors == 1 && disk.bot.invalid == 2)
}

@Test func aStalledCommandIsResetRecovery() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  stick.faults = [.stallCBW]
  stick.log = []
  #expect(try disk.read(sector: 0, count: 1) == stick.sector(0, 1))
  // The reset request clears the device's side; each endpoint's halt after.
  #expect(stick.log == ["reset", "clear in", "clear out", "read 0 1 10"])
  #expect(!stick.haltedOut)
}

@Test func aStickThatCantBeResetIsLetBe() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  stick.faults = [.failAll]
  #expect(throws: SCSIError.gone) { try disk.read(sector: 0, count: 1) }
  #expect(disk.dead)
  let sent = stick.log.count
  #expect(throws: SCSIError.gone) { try disk.read(sector: 0, count: 1) }
  #expect(throws: SCSIError.gone) { try disk.flush() }
  #expect(stick.log.count == sent)  // nothing more asked of it
}

@Test func theTagChangesWithEachCommand() throws {
  let stick = Stick(sectors: 64)
  let disk = try probed(stick)
  _ = try disk.read(sector: 0, count: 1)
  let first = stick.cbw?.tag ?? 0
  _ = try disk.read(sector: 0, count: 1)
  #expect(stick.cbw?.tag == first &+ 1)
}
