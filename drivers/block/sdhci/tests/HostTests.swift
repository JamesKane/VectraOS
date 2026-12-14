// SPDX-License-Identifier: BSD-3-Clause

// bin/sdhci's requests over a model of the controller's registers: plain
// memory (a VMO mapped twice, the driver's and the model's), the controller
// played by the test. Review checks: they fail until the fault is fixed.

import DriverHost
import Node
@testable import SdHostController
import Sd
import Sys
import Synchronization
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

/// A disk over the model, and the model's view of the registers.
final class Model {
  let disk: SdhciDisk
  let view: Mapping
  init(_ disk: SdhciDisk, _ view: consuming Mapping) {
    self.disk = disk
    self.view = view
  }
}

func modelDisk() throws -> Model {
  let vmo = try VMO.create(size: 4096)
  let registers = try Registers.map(window: vmo, base: 0, size: 0x100)
  let view = try VMO.map(vmo, length: 4096)
  let host = Host(registers, k1: false, base: 50_000_000)
  let card = Host.Card(mmc: false, width: 4, rca: 1, highCapacity: true, sectors: 4096, name: "model",
                       highSpeed: false, mode: "default speed")
  return Model(try SdhciDisk(host, card: card, memory: ModelMemory()), view)
}

final class Answer: @unchecked Sendable {
  var value: NodeIPC.NodeError??
}

/// A write the card refuses in its response (R1's WP_VIOLATION, a write
/// protected card: it takes the data and discards it) is not answered as
/// written.
@Test func aWriteTheCardRefusesFails() throws {
  let model = try modelDisk()
  let disk = model.disk
  let at = model.view.address
  let answer = Answer()
  var bytes = [UInt8](repeating: 7, count: 512)
  bytes.withUnsafeMutableBytes { b in
    disk.start(.write, sector: 8, unsafe SectorBuffer(b)) { answer.value = .some($0) }
    at.storeBytes(of: UInt32(1 << 26), toByteOffset: Register.response, as: UInt32.self)
    at.storeBytes(of: Bits.commandComplete | Bits.transferComplete, toByteOffset: Register.normalStatus, as: UInt16.self)
    disk.serviceInterrupt()
  }
  #expect(answer.value != nil)
  #expect(answer.value != .some(nil), "the refused write was answered as done")
}

/// After a data error the card is still in its transfer: the driver stops
/// it (CMD12, the SD Host Controller Specification's error recovery) before
/// the next command, or the card takes no other.
@Test func aDataErrorIsFollowedByCMD12() throws {
  let model = try modelDisk()
  let disk = model.disk
  let at = UInt(bitPattern: model.view.address)
  let seen = Mutex<[UInt16]>([])
  let stop = Atomic<Bool>(false), stopped = Atomic<Bool>(false)
  var bytes = [UInt8](repeating: 0, count: 4096)
  bytes.withUnsafeMutableBytes { b in
    disk.start(.read, sector: 8, unsafe SectorBuffer(b)) { _ in }
    // The controller from here: it ends resets, notes each command and
    // completes it.
    _ = try? Sys.Thread.spawn {
      let r = UnsafeMutableRawPointer(bitPattern: at)!
      var last = r.load(fromByteOffset: Register.command, as: UInt16.self)
      while !stop.load(ordering: .acquiring) {
        if r.load(fromByteOffset: Register.softwareReset, as: UInt8.self) != 0 {
          r.storeBytes(of: UInt8(0), toByteOffset: Register.softwareReset, as: UInt8.self)
        }
        let c = r.load(fromByteOffset: Register.command, as: UInt16.self)
        if c != last {
          last = c
          seen.withLock { $0.append(c) }
          r.storeBytes(of: Bits.commandComplete | Bits.transferComplete, toByteOffset: Register.normalStatus, as: UInt16.self)
        }
      }
      stopped.store(true, ordering: .releasing)
    }.release()
    model.view.address.storeBytes(of: Bits.errorInterrupt, toByteOffset: Register.normalStatus, as: UInt16.self)
    model.view.address.storeBytes(of: UInt16(1 << 5), toByteOffset: Register.errorStatus, as: UInt16.self)  // data CRC
    disk.serviceInterrupt()
    // What it issued is in the register, noted by now or about to be.
    let final = model.view.address.load(fromByteOffset: Register.command, as: UInt16.self)
    stop.store(true, ordering: .releasing)
    while !stopped.load(ordering: .acquiring) {}
    let commands = seen.withLock { $0 } + [final]
    #expect(commands.contains { $0 >> 8 == 12 }, "commands after the error: \(commands.map { $0 >> 8 })")
  }
}
