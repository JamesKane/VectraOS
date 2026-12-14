// SPDX-License-Identifier: BSD-3-Clause

// bin/sdhci's requests over a model of the controller and its card: the
// registers as the SD Host Controller Specification has them (the status
// registers cleared by writing ones, the reset bits clearing themselves),
// each command answered as it is written, and the data transfers ended by
// the test.

import DriverHost
import Node
@testable import SdHostController
import Sd
import Sys
import Testing

final class ModelMemory: DMAMemory {
  var regions: [UnsafeMutableRawPointer] = []
  var bus: UInt64 = 0x1000_0000
  func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64) {
    let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 4096)
    p.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
    regions.append(p)
    defer { bus += UInt64(bytes) }
    return (p, bus)
  }
  deinit { for p in regions { p.deallocate() } }
}

/// The controller and the card behind it.
final class ModelSd: RegisterFile {
  var bytes = [UInt8](repeating: 0, count: 0x100)
  /// The commands written, by index.
  var commands: [Int] = []
  /// What the card answers each command with (its R1).
  var answers: [Int: UInt32] = [:]

  func raw(_ o: Int, _ width: Int) -> UInt64 {
    (0..<width).reduce(0) { $0 | UInt64(bytes[o + $1]) << (8 * UInt64($1)) }
  }
  func set(_ o: Int, _ width: Int, _ v: UInt64) {
    for i in 0..<width { bytes[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
  }
  var normal: UInt16 {
    get { UInt16(raw(Register.normalStatus, 2)) }
    set { set(Register.normalStatus, 2, UInt64(newValue)) }
  }
  var error: UInt16 {
    get { UInt16(raw(Register.errorStatus, 2)) }
    set { set(Register.errorStatus, 2, UInt64(newValue)) }
  }

  func load8(_ o: Int) -> UInt8 { bytes[o] }
  func load16(_ o: Int) -> UInt16 {
    // The error interrupt is read only: an error bit is set.
    if o == Register.normalStatus { return normal | (error != 0 ? Bits.errorInterrupt : 0) }
    return UInt16(raw(o, 2))
  }
  func load32(_ o: Int) -> UInt32 { UInt32(raw(o, 4)) }
  func load64(_ o: Int) -> UInt64 { raw(o, 8) }
  func store8(_ o: Int, _ v: UInt8) {
    if o == Register.softwareReset {
      if v & (Bits.resetData | Bits.resetAll) != 0 { normal &= ~(Bits.transferComplete | Bits.dmaInterrupt) }
      if v & (Bits.resetCommand | Bits.resetAll) != 0 { normal &= ~Bits.commandComplete }
      return
    }
    bytes[o] = v
  }
  func store16(_ o: Int, _ v: UInt16) {
    switch o {
    case Register.normalStatus: normal &= ~v
    case Register.errorStatus: error &= ~v
    case Register.command:
      set(o, 2, UInt64(v))
      let index = Int(v >> 8)
      commands.append(index)
      set(Register.response, 4, UInt64(answers[index] ?? 0))
      normal |= Bits.commandComplete
      if v & 3 == 3 { normal |= Bits.transferComplete }  // busy, over at once
    default: set(o, 2, UInt64(v))
    }
  }
  func store32(_ o: Int, _ v: UInt32) { set(o, 4, UInt64(v)) }
  func store64(_ o: Int, _ v: UInt64) { set(o, 8, v) }

  /// The data transfer under way ends, well or with `error`.
  func finish(error: UInt16 = 0) {
    if error == 0 { normal |= Bits.transferComplete } else { self.error |= error }
  }
}

func modelDisk(readOnly: Bool = false) throws -> (SdhciDisk<ModelSd>, ModelSd) {
  let model = ModelSd()
  let host = Host(model, k1: false, base: 50_000_000)
  let card = SdCard(mmc: false, width: 4, rca: 1, highCapacity: true, sectors: 4096, name: "model",
                    highSpeed: false, mode: "default speed", readOnly: readOnly)
  return (try SdhciDisk(host, card: card, memory: ModelMemory()), model)
}

/// What each request was answered, in order.
final class Answers: @unchecked Sendable {
  var all: [NodeIPC.NodeError?] = []
}

/// Starts a request over `bytes`, which the caller keeps until it ends.
func start(_ disk: SdhciDisk<ModelSd>, _ op: SdOp, _ sector: UInt64, _ bytes: UnsafeMutableRawBufferPointer,
           _ answers: Answers) {
  disk.start(op, sector: sector, unsafe SectorBuffer(bytes)) { answers.all.append($0) }
}

/// A card programs a write after it has answered it: what goes wrong then
/// is in CMD13's status, and the write isn't answered as done.
@Test func aWriteTheCardFailsAfterItsAnswerFails() throws {
  let (disk, model) = try modelDisk()
  let answers = Answers()
  var bytes = [UInt8](repeating: 7, count: 512)
  bytes.withUnsafeMutableBytes { b in
    start(disk, .write, 8, b, answers)
    model.finish()
    disk.serviceInterrupt()
    #expect(answers.all == [nil])
    model.answers[13] = 1 << 19  // ERROR, the write's own answer clean
    start(disk, .write, 9, b, answers)
    model.finish()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [nil, .io])
  #expect(model.commands == [24, 13, 24, 13])
}

/// The data command's response says what was wrong with it.
@Test func aReadTheCardRefusesInItsResponseFails() throws {
  let (disk, model) = try modelDisk()
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  model.answers[17] = 1 << 31  // OUT_OF_RANGE
  bytes.withUnsafeMutableBytes { b in
    start(disk, .read, 8, b, answers)
    model.finish()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [.io])
}

/// After a data error the card is still in its transfer: the driver stops
/// it (CMD12), reads its status, and the next request goes on.
@Test func aDataErrorIsFollowedByCMD12() throws {
  let (disk, model) = try modelDisk()
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 4096)
  bytes.withUnsafeMutableBytes { b in
    start(disk, .read, 8, b, answers)
    model.finish(error: 1 << 5)  // data CRC
    disk.serviceInterrupt()
    #expect(model.commands == [18, 12, 13])
    start(disk, .read, 8, b, answers)
    disk.serviceInterrupt()  // nothing of the failed one's is left to end it
    #expect(answers.all == [.io])
    model.finish()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [.io, nil])
}

/// A write-protected card (its CSD) takes no write.
@Test func aWriteProtectedCardIsReadOnly() throws {
  let (disk, model) = try modelDisk(readOnly: true)
  #expect(disk.readOnly)
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in start(disk, .write, 0, b, answers) }
  #expect(answers.all == [.denied])
  #expect(model.commands.isEmpty)
  // CSD bit n is word bit n - 8: TMP_WRITE_PROTECT is 12, PERM 13.
  #expect(CSD([1 << 4, 0, 0, 1 << 22])?.readOnly == true)
  #expect(CSD([1 << 5, 0, 0, 1 << 22])?.readOnly == true)
  #expect(CSD([0, 0, 0, 1 << 22])?.readOnly == false)
}

/// A reset fails everything outstanding, the card's transfer stopped; a
/// transfer the controller had ended is answered as it ended.
@Test func aResetFailsWhatIsOutstanding() throws {
  let (disk, model) = try modelDisk()
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    start(disk, .read, 0, b, answers)
    start(disk, .read, 1, b, answers)
    disk.reset()
    #expect(answers.all == [.io, .io])
    #expect(model.commands == [17, 12, 13])
    // Ended, its interrupt lost: taken as it ended, the one behind it failed.
    start(disk, .read, 2, b, answers)
    start(disk, .read, 3, b, answers)
    model.finish()
    disk.reset()
  }
  #expect(answers.all == [.io, .io, nil, .io])
}

/// A card may set OUT_OF_RANGE after a transfer that reached its last
/// sector, and say so in the next command's response: that one succeeded.
@Test func outOfRangeLeftByTheLastSectorFailsNothing() throws {
  let (disk, model) = try modelDisk()
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 1024)
  bytes.withUnsafeMutableBytes { b in
    start(disk, .read, 4094, b, answers)
    model.finish()
    disk.serviceInterrupt()
    model.answers[18] = 1 << 31
    start(disk, .read, 0, b, answers)
    model.finish()
    disk.serviceInterrupt()
    // Anywhere else it is the transfer's own.
    start(disk, .read, 0, b, answers)
    model.finish()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [nil, nil, .io])
}
