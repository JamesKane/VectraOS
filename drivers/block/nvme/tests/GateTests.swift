// SPDX-License-Identifier: BSD-3-Clause

// What may be written of a disk that holds other systems (Gate.swift,
// Writable.swift): the check itself at each edge, what a controller is
// sent, and which tables are believed.

import DriverHost
import Node
import Sd
import Sys
import Testing

@testable import NvmeController

/// Blocks 1000 to 1999 of namespace 1.
private let gate = NvmeGate(window: .blocks(first: 1000, last: 1999), namespace: 1)
private let changing = [Nvme.Opcode.write, Nvme.Opcode.writeZeroes, Nvme.Opcode.writeUncorrectable]

@Test(arguments: changing) func aWriteIsHeldToThePartition(_ opcode: UInt8) {
  func permits(_ sector: UInt64, _ count: UInt64, namespace: UInt32 = 1) -> Bool {
    gate.permits(io: opcode, namespace: namespace, sector: sector, count: count)
  }
  #expect(permits(1000, 1) && permits(1999, 1) && permits(1000, 1000))
  // One before, one after, and across either edge.
  #expect(!permits(999, 1) && !permits(2000, 1))
  #expect(!permits(999, 2) && !permits(1999, 2) && !permits(1000, 1001) && !permits(999, 1002))
  // Lengths and places whose sum overflows, and none.
  #expect(!permits(1999, .max) && !permits(1000, .max) && !permits(.max, 1) && !permits(.max, .max) && !permits(1001, .max - 1000))
  #expect(!permits(1500, 0) && !permits(0, 1))
  #expect(!permits(1500, 1, namespace: 2) && !permits(1500, 1, namespace: .max))
}

@Test func everyRangeOfATrimIsHeldToThePartition() {
  func permits(_ ranges: [(UInt64, UInt64)]) -> Bool {
    gate.permits(io: Nvme.Opcode.datasetManagement, namespace: 1, sector: 0, count: 1, ranges: ranges.map { (sector: $0.0, count: $0.1) })
  }
  #expect(permits([(1000, 1000)]) && permits([(1000, 1), (1999, 1)]))
  #expect(!permits([]))
  #expect(!permits([(999, 1)]) && !permits([(2000, 1)]))
  #expect(!permits([(1000, 10), (1990, 11)]) && !permits([(0, 1), (1000, 10)]) && !permits([(1000, 10), (1500, .max), (1600, 1)]))
}

@Test func onlyWhatIsKnownIsSent() {
  let none = NvmeGate(namespace: 1), whole = NvmeGate(window: .whole, namespace: 1)
  for opcode in UInt8.min...UInt8.max {
    let known = [0x00, 0x01, 0x02, 0x04, 0x08].contains(opcode)
    #expect(gate.permits(io: opcode, namespace: 1, sector: 1000, count: 1) == known)
    #expect(none.permits(io: opcode, namespace: 1, sector: 1000, count: 1) == (opcode == 0x02))
    // Admin: Identify and the two queues; a feature on a disk wholly ours; no format, sanitize or firmware on any.
    let reads = [0x01, 0x05, 0x06].contains(opcode)
    #expect(gate.permits(admin: opcode) == reads && none.permits(admin: opcode) == reads)
    #expect(whole.permits(admin: opcode) == (reads || opcode == 0x09))
  }
}

/// A disk with one partition that may be written: a write outside is refused, or across its edge, and the controller
/// sees none of it; a reset leaves it so, and the gate opens once.
@Test func aControllerIsSentNoWriteOutsideThePartition() throws {
  let model = ModelNvme()
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in false })
  #expect(!disk.allow(first: 10, last: 4096) && !disk.allow(first: 11, last: 10))
  #expect(disk.allow(first: 1000, last: 1999) && !disk.allow(first: 0, last: 4095))
  #expect(disk.readOnly && disk.writablePart?.first == 1000 && disk.writablePart?.last == 1999)
  let answers = Answers()
  var bytes = [UInt8](repeating: 0, count: 512 * 512)
  bytes.withUnsafeMutableBytes { b in
    func write(_ sector: UInt64, _ count: Int) {
      disk.start(.write, sector: sector, unsafe SectorBuffer(UnsafeMutableRawBufferPointer(rebasing: b[0..<(count * 512)]))) { answers.all.append($0) }
      model.completeAll()
      disk.serviceInterrupt()
    }
    for round in 0..<2 {
      for (sector, count) in [(999, 1), (2000, 1), (999, 2), (1999, 2), (0, 1), (4095, 1), (1500, 512)] as [(UInt64, Int)] { write(sector, count) }
      #expect(answers.all == [NodeIPC.NodeError?](repeating: .denied, count: 7))
      #expect(model.ioOpcodes.isEmpty)
      answers.all = []
      if round == 0 { disk.reset() }
    }
    write(1000, 1)
    write(1999, 1)
    write(1488, 512)
    disk.flush { answers.all.append($0) }
    model.completeAll()
    disk.serviceInterrupt()
  }
  #expect(answers.all == [nil, nil, nil, nil])
  for (opcode, at) in zip(model.ioOpcodes, model.ioBlocks) where opcode != 0 {
    #expect(opcode == 0x01 && at.first >= 1000 && at.first + at.count <= 2000)
  }
  #expect(model.ioOpcodes.last == 0)
  #expect(!model.adminOpcodes.contains(0x09))
}

/// A partition of 64 GiB far into a disk, past block 2^32, across it, and before it as the board's is, in blocks of either size, through what a write
/// goes through: its first and last blocks are written, and one more on either side, one that only its low 32 bits put inside, and a request in
/// pieces of which one alone lies past an end send nothing at all.
@Test(arguments: [9, 12] as [UInt8], [1 << 32 + 8, 1 << 32 - 8, 3 << 32, 707_790_848] as [UInt64])
func theEdgesAreThePartitionsHoweverFarIn(_ shift: UInt8, _ first: UInt64) throws {
  let size = 1 << Int(shift), last = first + (UInt64(64 << 30) >> UInt64(shift)) - 1
  let model = ModelNvme()
  model.blocks = last + 100_000
  model.blockShift = shift
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in false })
  #expect(disk.sectorSize == size && disk.sectors == last + 100_000)
  #expect(disk.allow(first: first, last: last))
  let answers = Answers()
  let long = 3 * Nvme.slotBytes / size, n = UInt64(long)  // three pieces
  var bytes = [UInt8](repeating: 0, count: long * size)
  bytes.withUnsafeMutableBytes { b in
    func data(_ count: Int) -> SectorBuffer { unsafe SectorBuffer(UnsafeMutableRawBufferPointer(rebasing: b[0..<(count * size)])) }
    func write(_ sector: UInt64, _ count: Int) {
      disk.start(.write, sector: sector, data(count)) { answers.all.append($0) }
      model.completeAll()
      disk.serviceInterrupt()
    }
    var outside = [(first - 1, 1), (last + 1, 1), (first - 1, 2), (last, 2), (last - n + 2, long), (first - 1, long), (last + 1 - n / 3, long)]
    for low in [first & 0xFFFF_FFFF, last & 0xFFFF_FFFF] where low < first || low > last { outside.append((low, 1)) }
    for (sector, count) in outside {
      write(sector, count)
      #expect(answers.all == [.denied] && model.ioOpcodes.isEmpty, "\(count) from \(sector)")
      answers.all = []
      // And had the check before it let it by, what one command holds of it isn't queued.
      guard count * size <= Nvme.slotBytes else { continue }
      let request = NvmeDisk<ModelNvme>.Request(1) { _ in }
      let sent = disk.send(.init(opcode: 0x01, sector: sector, data: data(count), request: request), in: 0)
      #expect(!sent && model.ioOpcodes.isEmpty)
      _ = disk.takeRefused()
    }
    for (sector, count) in [(first, 1), (last, 1), (first, long), (last - n + 1, long)] {
      write(sector, count)
      #expect(answers.all == [nil])
      answers.all = []
      // What the controller was told: these blocks, each once, in order.
      var at = sector
      for c in model.ioBlocks {
        #expect(c.first == at && c.first >= first && c.first + c.count - 1 <= last)
        at += c.count
      }
      #expect(at == sector + UInt64(count) && model.ioBlocks.count == (count == 1 ? 1 : 3))
      model.ioBlocks = []
    }
  }
  #expect(model.ioOpcodes == [UInt32](repeating: 0x01, count: 8))
}

/// The last place: a command built wrong by all that comes before it isn't queued.
@Test func aCommandTheGateRefusesIsNotQueued() throws {
  let model = ModelNvme()
  let disk = try NvmeDisk(model, memory: NvmeMemory(model), writable: { _ in false })
  #expect(disk.allow(first: 1000, last: 1999))
  let answers = Answers()
  let request = NvmeDisk<ModelNvme>.Request(1) { answers.all.append($0) }
  var bytes = [UInt8](repeating: 0, count: 512)
  bytes.withUnsafeMutableBytes { b in
    let sent = disk.send(.init(opcode: 0x01, sector: 999, data: unsafe SectorBuffer(b), request: request), in: 0)
    #expect(!sent)
    let formatted = disk.io.submit(model, stride: 8 / 2, past: disk.gate, opcode: 0x80, id: 0, nsid: 1)
    #expect(!formatted)
  }
  #expect(disk.takeRefused().count == 1 && request.failure == .denied)
  #expect(model.ioOpcodes.isEmpty)
}

// MARK: The table

private final class Bytes {
  var all: [UInt8]
  let sectors: UInt64
  /// Called before each read.
  var reads = 0
  var before: ((Bytes) -> Void)?
  init(_ all: [UInt8]) {
    self.all = all
    sectors = UInt64(all.count / 512)
  }
  func read(_ sector: UInt64, _ count: Int) -> [UInt8]? {
    reads += 1
    before?(self)
    let at = Int(sector) * 512
    guard at + count * 512 <= all.count else { return nil }
    return Array(all[at..<(at + count * 512)])
  }
}

private let ours = GPT.guid("0be1a5c1-e4ef-11f1-9e3d-c0742bf94234")!

/// A disk of 16 MiB: an ESP, `taisce` with our GUID and one more, and `edit` over its entries, sealed again in both copies.
private func disk(_ edit: (inout [UInt8], _ entries: Int) -> Void = { _, _ in }) throws -> Bytes {
  let sectors: UInt64 = 32768
  var n: UInt8 = 0
  let parts = [GPT.Partition(name: "esp", sectors: 4096, type: GPT.efiType), GPT.Partition(name: "taisce", sectors: 8192),
               GPT.Partition(name: "other", sectors: 4096, type: GPT.efiType)]
  // The disk's GUID is the first asked for, then each partition's.
  let writes = try GPT.table(parts, sectors: sectors) {
    n += 1
    return n == 3 ? ours : [UInt8](repeating: n, count: 16)
  }
  var all = [UInt8](repeating: 0, count: Int(sectors) * 512)
  for w in writes { all.replaceSubrange(Int(w.offset)..<(Int(w.offset) + w.bytes.count), with: w.bytes) }
  var table = Array(all[1024..<(1024 + 16384)])
  edit(&table, 128)
  func put32(_ at: Int, _ v: UInt32) { for i in 0..<4 { all[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) } }
  for (header, entries) in [(512, 1024), (all.count - 512, all.count - 512 - 16384)] {
    all.replaceSubrange(entries..<(entries + 16384), with: table)
    put32(header + 88, GPT.crc32(table[...]))
    put32(header + 16, 0)
    put32(header + 16, GPT.crc32(all[header..<(header + 92)]))
  }
  return Bytes(all)
}

private func choose(_ d: Bytes, _ named: [[UInt8]] = [ours]) -> NvmeWritable.Choice {
  NvmeWritable.choose(named, sectorSize: 512, sectors: d.sectors) { d.read($0, $1) }
}

private func refused(_ c: NvmeWritable.Choice) -> String? {
  if case .refused(let why) = c { return why }
  return nil
}

private func put(_ t: inout [UInt8], _ at: Int, _ v: UInt64) {
  for i in 0..<8 { t[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
}

@Test func thePartitionNamedIsTheOneThatMayBeWritten() throws {
  #expect(choose(try disk()) == .partition(name: "taisce", first: 2048 + 4096, last: 2048 + 4096 + 8192 - 1))
  #expect(choose(try disk(), []) == .none)
  #expect(choose(try disk(), [[UInt8](repeating: 0xAB, count: 16)]) == .none)
  // A disk with no table.
  #expect(choose(Bytes([UInt8](repeating: 0, count: 1 << 20))) == .none)
}

/// A table in blocks of either size, its partition past block 2^32: the place chosen is in the disk's own blocks.
@Test(arguments: [512, 4096]) func thePlaceIsInTheDisksBlocks(_ size: Int) throws {
  let sectors: UInt64 = 1 << 34, before: UInt64 = 1 << 32 + 1 << 20, long = UInt64(64 << 30 / size)
  var n: UInt8 = 0
  let writes = try GPT.table([GPT.Partition(name: "root", sectors: before, type: GPT.efiType), GPT.Partition(name: "taisce", sectors: long)],
                             sectors: sectors, sectorSize: size) {
    n += 1
    return n == 3 ? ours : [UInt8](repeating: n, count: 16)
  }
  let c = NvmeWritable.choose([ours], sectorSize: size, sectors: sectors) { sector, count in
    var out = [UInt8](repeating: 0, count: count * size)
    let from = sector * UInt64(size)
    for w in writes {
      let at = UInt64(w.offset)
      for (i, b) in w.bytes.enumerated() where at + UInt64(i) >= from && at + UInt64(i) < from + UInt64(out.count) { out[Int(at + UInt64(i) - from)] = b }
    }
    return out
  }
  let first = UInt64(1 << 20 / size) + before
  #expect(c == .partition(name: "taisce", first: first, last: first + long - 1))
}

@Test func aTableWithAnythingWrongGivesNoPartition() throws {
  let first = UInt64(2048 + 4096)
  // Its type another's.
  #expect(refused(choose(try disk { t, n in t.replaceSubrange(n..<(n + 16), with: GPT.efiType) }))?.contains("type") == true)
  // Two with the GUID, whatever the other's type.
  #expect(refused(choose(try disk { t, n in t.replaceSubrange((2 * n + 16)..<(2 * n + 32), with: ours) }))?.contains("two of") == true)
  // Ours over its neighbour's first block, a neighbour inside ours, and two others sharing one.
  #expect(refused(choose(try disk { t, n in put(&t, n + 40, first + 8192) }))?.contains("overlap") == true)
  #expect(refused(choose(try disk { t, n in
    put(&t, 2 * n + 32, first + 5)
    put(&t, 2 * n + 40, first + 6)
  }))?.contains("overlap") == true)
  #expect(refused(choose(try disk { t, n in
    put(&t, 2 * n + 32, 2048)
    put(&t, 2 * n + 40, 2048)
  }))?.contains("overlap") == true)
  // Over the tables, past the disk, backwards.
  #expect(refused(choose(try disk { t, n in put(&t, n + 32, 2) })) != nil)
  #expect(refused(choose(try disk { t, n in put(&t, n + 40, .max) }))?.contains("outside") == true)
  #expect(refused(choose(try disk { t, n in put(&t, n + 40, first - 1) }))?.contains("outside") == true)
}

@Test func theTwoCopiesMustAgreeAndStayAsTheyAre() throws {
  // Either copy damaged.
  for at in [512 + 60, 1024 + 40, 32767 * 512 + 60, 32767 * 512 - 16384 + 40] {
    let d = try disk()
    d.all[at] ^= 1
    #expect(refused(choose(d))?.contains("damaged") == true)
  }
  // Both good, and not the same: the backup of a table in which ours lay elsewhere.
  let a = try disk(), b = try disk { t, n in put(&t, n + 32, 2048 + 4096 + 8) }
  a.all.replaceSubrange((a.all.count - 512 - 16384)..., with: b.all[(b.all.count - 512 - 16384)...])
  #expect(refused(choose(a))?.contains("differ") == true)
  // Changed, whole and good again, after it was read once.
  let c = try disk()
  let calls = Bytes(c.all)
  _ = choose(calls)
  c.before = { d in if d.reads == calls.reads / 2 + 1 { d.all = b.all } }
  #expect(refused(choose(c))?.contains("changed") == true)
}

@Test func theNamedPartitionsComeFromTheArguments() {
  #expect(NvmeWritable.named(["nvme", "--write-partition=0be1a5c1-e4ef-11f1-9e3d-c0742bf94234", "--noncoherent"]) == [ours])
  let both = ["--write-partition=0be1a5c1-e4ef-11f1-9e3d-c0742bf94234", "--show-partition=4b7e1c5a-3d0e-9a4f-8c21-560bd739e412"]
  #expect(NvmeWritable.named(both) == [ours] && NvmeWritable.named(both, show: true) == [GPT.guid("4b7e1c5a-3d0e-9a4f-8c21-560bd739e412")!])
  #expect(NvmeWritable.named([both[0]], show: true).isEmpty && NvmeWritable.named([both[1]]).isEmpty)
  #expect(NvmeWritable.named(["nvme", "--write-partition=", "--write-partition=0be1a5c1", "0be1a5c1-e4ef-11f1-9e3d-c0742bf94234"]).isEmpty)
}
