// SPDX-License-Identifier: BSD-3-Clause

// bin/nvme: the block class over NVMe controllers (NvmeDisk). It takes the
// controller it was handed from firmware, its first active namespace as the
// disk, memory the controller reaches through its Stream, and serves
// sd(3)'s directory (drivers/block/lib) at `sd`, which devmgr binds at
// /dev/sdN<n>: requests
// start on the unit's dispatcher's thread, and the controller's interrupt
// (MSI-X, else INTx: then a lost one costs a 50 ms poll) ends them on a
// thread of its own. A disk is read-only unless Writable.swift says
// otherwise, and the driver refuses its writes itself, before the
// controller sees one. The tree's `status` says how the disk is.

import DriverHost
import IPC
import Node
import Sd
import Sys

@main struct NvmeDriver {
  static func main() {
    let start = Startup.current
    var resources = DeviceResources(take: { start.take($0)?.release() })
    guard let export = start.export() else { Process.exit(code: 2) }
    do throws(Status) {
      try SdProgram.run("nvme", export) { () throws(Status) in try open(&resources) }
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }

  static func open(_ resources: inout DeviceResources) throws(Status) -> (disk: Disk, line: String, status: () -> String) {
    guard let stream = resources.takeBTI() else { throw .notFound }
    let config = try resources.mapConfig()
    // Memory decoding and bus mastering on (the function's last holder left
    // bus mastering off), and relaxed ordering off, as behind an IOMMU's
    // translation FreeBSD has it on the CIX Sky1.
    config.store16(4, config.load16(4) | 0x6)
    if let pcie = pciCapability(config, 0x10) { config.store16(pcie + 8, config.load16(pcie + 8) & ~UInt16(0x10)) }
    let irq = try PCIInterrupt(resources, config: config)
    let vendor = resources.function.vendor
    let disk = try NvmeDisk(MappedRegisters(try resources.map(bar: 0)), memory: PinnedMemory(bti: stream),
                            writable: { NvmeWritable.allows($0, function: vendor, scratch: writesScratch) })
    let id = disk.identity
    // Identify's data came by the controller's DMA: another vendor there
    // means it did not reach this memory.
    guard id.vendor == vendor else {
      print("nvme: " + resources.function.place + ": Identify's vendor is not the function's: its DMA did not reach memory")
      throw .io
    }
    let msix = irq.msix
    let thread = try InterruptThread(irq.handle, lossy: !msix) { _, ack in
      // Acked (the vector unmasked) before the queue is read, so a
      // completion posted while it is read raises the interrupt again.
      ack()
      disk.serviceInterrupt()
    }
    // One partition, if the record names it (`write-partition`): found
    // once, now, before the disk is served to anyone.
    var part = ""
    // Asked only to show it (`show-partition`), it writes none, whatever
    // else it was asked.
    let shown = NvmeWritable.named(Startup.current.args, show: true)
    let named = shown.isEmpty ? NvmeWritable.named(Startup.current.args) : shown
    switch NvmeWritable.choose(named, sectorSize: disk.sectorSize, sectors: disk.capacity,
                               { GPT.read(disk, sector: $0, count: $1) }) {
    case .none:
      if !shown.isEmpty { print("nvme: \(resources.function.place): it has not the partition that would be written; nothing is") }
    case .refused(let why): print("nvme: \(resources.function.place): no partition may be written: \(why)")
    case .partition(let name, let first, let last):
      if !shown.isEmpty {
        print("nvme: \(resources.function.place): of this disk only the partition \(name) would be written, blocks \(first) to \(last) of \(disk.sectorSize) bytes; nothing is")
        break
      }
      guard disk.readOnly, disk.allow(first: first, last: last) else { break }
      part = name + " " + String(first) + " " + String(last)
      print("nvme: \(resources.function.place): of this disk only the partition \(name) may be written, blocks \(first) to \(last)")
    }
    var line = resources.function.place + ", " + id.model + ", serial " + id.serial + ", firmware " + id.firmware
    line += ", NVMe " + String(id.version >> 16) + "." + String(id.version >> 8 & 0xFF)
    line += ", namespace " + String(disk.namespace) + ", " + String(disk.sectors) + " sectors of " + String(disk.sectorSize)
    line += disk.readOnly ? (part.isEmpty ? ", read-only" : ", read-only but for a partition") : ", writable (the scratch disk)"
    if disk.writeCache { line += ", a write cache" }
    line += msix ? ", MSI-X" : ", INTx"
    let place = resources.function.place
    return (disk, line, {
      let (i, p) = thread.counts
      return "place \(place)\nmodel \(disk.model)\nserial \(disk.serial)\nnamespace \(disk.namespace)\nsectors \(disk.sectors)\n"
        + "sector \(disk.sectorSize)\nread-only \(disk.readOnly)\nwritable \(part.isEmpty ? "-" : part)\nwrite-cache \(disk.writeCache)\ntransfer \(disk.chunk)\n"
        + "interrupt \(msix ? "MSI-X" : "INTx")\nrequests \(disk.requests) failures \(disk.failures)\n"
        + "interrupts \(i) polls \(p)\n"
    })
  }
}
