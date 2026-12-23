// SPDX-License-Identifier: BSD-3-Clause

// bin/nvme over a model of an NVMe controller: its registers, its admin
// commands answered as they are rung, its I/O commands held until the test
// completes them. Bus addresses are this process's.

import DriverHost
import Node
@testable import NvmeController
import Sd
import Sys
import Testing

final class ModelNvme: RegisterFile {
  var cc: UInt32 = 0
  var csts: UInt32 = 0
  /// MQES (entries less one).
  var entries: UInt64 = 64
  var mdts: UInt8 = 0
  /// Its namespace: how many blocks, and a block's size as a power of two.
  var blocks: UInt64 = 4096, blockShift: UInt8 = 9
  /// Identify is answered with an error status.
  var failIdentify = false
  var enables = 0
  /// Identify's vendor and serial number.
  var vendor: UInt16 = 0x1B36
  var serial = "test"
  /// Every admin opcode taken, and every I/O one.
  var adminOpcodes: [UInt32] = [], ioOpcodes: [UInt32] = []
  /// The blocks of every I/O command taken.
  var ioBlocks: [(first: UInt64, count: UInt64)] = []
  /// Its memory was let go while it was still on.
  var releasedWhileOn = false
  var asq: UInt64 = 0, acq: UInt64 = 0
  var sq = [UInt64](repeating: 0, count: 2), cq = [UInt64](repeating: 0, count: 2)
  var head = [0, 0], tail = [0, 0]
  var phase: [UInt32] = [1, 1]
  var queueEntries = 0
  /// I/O commands taken and not completed: each its id.
  var held: [UInt16] = []
  var most = 0

  func load8(_ o: Int) -> UInt8 { 0 }
  func load16(_ o: Int) -> UInt16 { 0 }
  func load32(_ o: Int) -> UInt32 { o == 0x14 ? cc : o == 0x1C ? csts : 0 }
  func load64(_ o: Int) -> UInt64 { o == 0 ? (1 << 37) | (1 << 24) | (entries - 1) : 0 }
  func store8(_ o: Int, _ v: UInt8) {}
  func store16(_ o: Int, _ v: UInt16) {}
  func store64(_ o: Int, _ v: UInt64) {
    if o == 0x28 { asq = v }
    if o == 0x30 { acq = v }
  }
  func store32(_ o: Int, _ v: UInt32) {
    switch o {
    case 0x14:
      if v & 1 != 0 && cc & 1 == 0 {
        enables += 1
        sq = [asq, 0]
        cq = [acq, 0]
        head = [0, 0]
        tail = [0, 0]
        phase = [1, 1]
        held = []
        queueEntries = Int(min(entries, 64))
      }
      cc = v
      csts = v & 1 | (v >> 14 & 3 != 0 ? 2 << 2 : 0)  // a shutdown is complete at once
    case 0x1000, 0x1008:
      let q = o == 0x1000 ? 0 : 1
      while head[q] != Int(v) {
        take(q, at(sq[q] + UInt64(head[q] * 64)))
        head[q] = (head[q] + 1) % queueEntries
      }
    default: break
    }
  }

  func at(_ address: UInt64) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: UInt(address))! }

  func take(_ q: Int, _ e: UnsafeMutableRawPointer) {
    let dw0 = e.load(as: UInt32.self)
    let opcode = dw0 & 0xFF, id = UInt16(dw0 >> 16)
    guard q == 0 else {
      ioOpcodes.append(opcode)
      ioBlocks.append((e.loadUnaligned(fromByteOffset: 40, as: UInt64.self), UInt64(e.load(fromByteOffset: 48, as: UInt32.self) & 0xFFFF) + 1))
      held.append(id)
      most = max(most, held.count)
      return
    }
    adminOpcodes.append(opcode)
    let prp = e.load(fromByteOffset: 24, as: UInt64.self), cdw10 = e.load(fromByteOffset: 40, as: UInt32.self)
    var status: UInt32 = 0
    if opcode == 0x06 {
      if failIdentify {
        status = 2
      } else if cdw10 == 1 {
        at(prp).storeBytes(of: vendor, as: UInt16.self)
        for (i, b) in serial.utf8.enumerated() { at(prp).storeBytes(of: b, toByteOffset: 4 + i, as: UInt8.self) }
        at(prp).storeBytes(of: mdts, toByteOffset: 77, as: UInt8.self)
        at(prp).storeBytes(of: 1, toByteOffset: 525, as: UInt8.self)  // a write cache
      } else if cdw10 == 2 {
        at(prp).storeBytes(of: 1, as: UInt32.self)  // namespace 1
      } else {
        at(prp).initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        at(prp).storeBytes(of: blocks, as: UInt64.self)
        at(prp).storeBytes(of: blockShift, toByteOffset: 130, as: UInt8.self)
      }
    } else if opcode == 0x05 {
      cq[1] = prp
    } else if opcode == 0x01 {
      sq[1] = prp
    }
    complete(0, id, status)
  }

  func complete(_ q: Int, _ id: UInt16, _ status: UInt32 = 0) {
    at(cq[q] + UInt64(tail[q] * 16)).storeBytes(of: UInt32(id) | phase[q] << 16 | status << 17, toByteOffset: 12,
                                                as: UInt32.self)
    tail[q] = (tail[q] + 1) % queueEntries
    if tail[q] == 0 { phase[q] ^= 1 }
  }

  /// Completes every I/O command held.
  func completeAll() {
    let all = held
    held = []
    for id in all { complete(1, id) }
  }
}

final class NvmeMemory: DMAMemory {
  let model: ModelNvme
  var regions: [UnsafeMutableRawPointer] = []
  init(_ model: ModelNvme) { self.model = model }
  func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64) {
    let p = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 4096)
    p.initializeMemory(as: UInt8.self, repeating: 0, count: bytes)
    regions.append(p)
    return (p, UInt64(UInt(bitPattern: p)))
  }
  deinit {
    model.releasedWhileOn = model.cc & 1 != 0
    for p in regions { p.deallocate() }
  }
}

final class Answers: @unchecked Sendable {
  var all: [NodeIPC.NodeError?] = []
}

/// A setup that fails after the controller is on turns it off before the
/// memory it was given is let go.
@Test func aFailedSetupTurnsTheControllerOffBeforeItsMemoryGoes() {
  let model = ModelNvme()
  model.failIdentify = true
  #expect(throws: (any Error).self) { _ = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true }) }
  #expect(model.enables == 1)
  #expect(model.cc & 1 == 0)
  #expect(!model.releasedWhileOn)
}

/// A disk that goes (its driver fails later) turns the controller off too.
@Test func aDiskThatGoesTurnsItsControllerOffFirst() throws {
  let model = ModelNvme()
  do { _ = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true }) }
  #expect(model.cc & 1 == 0)
  #expect(!model.releasedWhileOn)
}

/// A submission queue holds one command less than its entries: no more are
/// under way.
@Test func aSmallQueueIsNotOverrun() throws {
  let model = ModelNvme()
  model.entries = 4
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true })
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    for s in 0..<8 { disk.start(.write, sector: UInt64(s), unsafe SectorBuffer(b)) { answers.all.append($0) } }
    #expect(model.held.count == 3)
    for _ in 0..<8 {
      model.completeAll()
      disk.serviceInterrupt()
    }
  }
  #expect(model.most == 3)
  #expect(answers.all == [NodeIPC.NodeError?](repeating: nil, count: 8))
}

/// A transfer limit larger than a slot, however large, leaves the slot's.
@Test(arguments: [0, 1, 5, 51, 52, 255]) func aTransferLimitDoesNotShrinkASlotToNothing(_ mdts: Int) throws {
  let model = ModelNvme()
  model.mdts = UInt8(mdts)
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true })
  #expect(disk.chunk == (mdts == 1 ? 8192 : Nvme.slotBytes))
}

/// A reset turns the controller off and on, fails what was outstanding,
/// and the disk goes on.
@Test func aResetFailsWhatIsOutstandingAndTheDiskGoesOn() throws {
  let model = ModelNvme()
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true })
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    disk.start(.write, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
    disk.flush { answers.all.append($0) }
    disk.reset()
    #expect(answers.all == [.io, .io])
    #expect(model.enables == 2 && !disk.dead)
    disk.start(.write, sector: 1, unsafe SectorBuffer(b)) { answers.all.append($0) }
    model.completeAll()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [.io, .io, nil])
}

/// Until Identify has said what the controller is, and for good where the
/// caller says no, it is sent only what reads or makes queues: no write,
/// no flush, and no feature set, on a reset too.
@Test func aReadOnlyControllerIsSentNothingThatChangesIt() throws {
  let model = ModelNvme()
  model.serial = "somebody's"
  var asked: [NvmeIdentity] = []
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: {
    asked.append($0)
    return $0.serial == "athanor-scratch"
  })
  #expect(asked.count == 1)
  #expect(asked.first?.vendor == 0x1B36)
  #expect(asked.first?.serial == "somebody's")
  #expect(disk.readOnly)
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    disk.start(.write, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
    disk.flush { answers.all.append($0) }
    #expect(answers.all == [.denied, nil])
    disk.reset()
    disk.start(.write, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
    disk.start(.read, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
    model.completeAll()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [.denied, nil, .denied, nil])
  #expect(model.ioOpcodes == [0x02])
  #expect(!model.adminOpcodes.contains(0x09))
  #expect(model.enables == 2)
}

/// A shutdown leaves the controller off, and the disk answers nothing more.
@Test func aShutDownDiskFailsEveryRequest() throws {
  let model = ModelNvme()
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in true })
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    disk.start(.read, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
    disk.shutDown()
    #expect(model.cc & 1 == 0 && model.cc >> 14 & 3 == 1)
    disk.start(.read, sector: 0, unsafe SectorBuffer(b)) { answers.all.append($0) }
  }
  #expect(answers.all == [.io, .io])
}

/// Only QEMU's scratch disk may be written, and only by a driver started to:
/// a board's image starts it without the argument, so no disk is.
@Test func onlyTheScratchDiskMayBeWritten() {
  func allows(_ vendor: UInt16 = 0x1B36, _ serial: String = "athanor-scratch", function: UInt16 = 0x1B36,
              scratch: Bool = true) -> Bool {
    NvmeWritable.allows(NvmeIdentity(vendor: vendor, model: "m", serial: serial, firmware: "f", version: 0x10400),
                        function: function, scratch: scratch)
  }
  #expect(allows())
  #expect(!allows(scratch: false))
  #expect(!allows(0x144D) && !allows(function: 0x144D) && !allows(0x144D, function: 0x144D))
  for serial in ["", "athanor-esp", "athanor-scratch2", "athanor-scratc", "Athanor-Scratch", "S4EVNX0N"] { #expect(!allows(0x1B36, serial)) }
}
