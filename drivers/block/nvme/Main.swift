// SPDX-License-Identifier: BSD-3-Clause

// bin/nvme: the block class over NVMe controllers (NvmeDisk). It takes each
// controller it was handed from firmware, its first active namespace as the
// disk, memory the controller reaches through its Stream, and serves
// sd(3)'s directory (drivers/block/lib) for it, `sdN0`, `sdN1`: requests
// start on the unit's dispatcher's thread, and the controller's interrupt
// (MSI-X, else INTx: then a lost one costs a 50 ms poll) ends them on a
// thread of its own. A disk is read-only unless Writable.swift says
// otherwise, and the driver refuses its writes itself, before the
// controller sees one. The tree's `nvme` says how each disk is.

import DriverHost
import IPC
import Node
import Sd
import Sys

@main struct NvmeDriver {
  static func main() {
    let start = Startup.current
    let arguments = Array(start.args.dropFirst())
    let units: SdUnits
    do throws(Status) { units = try SdUnits(driver: "nvme", letter: "N") } catch { Process.exit(code: 1) }
    // Every function's handles first: a shared pin's Line comes with one.
    var devices: [Device] = []
    for f in DeviceResources.functions { devices.append(Device(f)) }
    for d in devices { units.add { () throws(Status) in try d.start(arguments) } }
    guard let export = start.export() else { Process.exit(code: 2) }
    do throws(Status) { try units.serve(export) } catch { Process.exit(code: 1) }
    _ = consume devices
  }
}

/// A controller this program was handed: its handles, kept while it runs.
final class Device {
  let function: GrantedFunction
  var resources: DeviceResources

  init(_ f: GrantedFunction) {
    function = f
    resources = DeviceResources(f)
  }

  func start(_ arguments: [String]) throws(Status) -> (disk: Disk, line: String, status: () -> String) {
    guard let stream = resources.takeBTI() else { throw .notFound }
    let config = try resources.mapConfig()
    // Memory decoding and bus mastering on (the function's last holder left
    // bus mastering off), and relaxed ordering off, as behind an IOMMU's
    // translation FreeBSD has it on the CIX Sky1.
    config.store16(4, config.load16(4) | 0x6)
    if let pcie = pciCapability(config, 0x10) { config.store16(pcie + 8, config.load16(pcie + 8) & ~UInt16(0x10)) }
    let irq = try PCIInterrupt(resources, config: config)
    let vendor = function.vendor
    let disk = try NvmeDisk(MappedRegisters(try resources.map(bar: 0)), memory: PinnedMemory(bti: stream),
                            writable: { NvmeWritable.allows($0, function: vendor, arguments: arguments) })
    let id = disk.identity
    // Identify's data came by the controller's DMA: another vendor there
    // means it did not reach this memory.
    guard id.vendor == vendor else {
      print("nvme: " + function.place + ": Identify's vendor is not the function's: its DMA did not reach memory")
      throw .io
    }
    let msix = irq.msix
    let thread = try InterruptThread(irq.handle, lossy: !msix) { _, ack in
      // Acked (the vector unmasked) before the queue is read, so a
      // completion posted while it is read raises the interrupt again.
      ack()
      disk.serviceInterrupt()
    }
    var line = function.place + ", " + id.model + ", serial " + id.serial + ", firmware " + id.firmware
    line += ", NVMe " + String(id.version >> 16) + "." + String(id.version >> 8 & 0xFF)
    line += ", namespace " + String(disk.namespace) + ", " + String(disk.sectors) + " sectors of " + String(disk.sectorSize)
    line += disk.readOnly ? ", read-only" : ", writable (the scratch disk)"
    if disk.writeCache { line += ", a write cache" }
    line += msix ? ", MSI-X" : ", INTx"
    let place = function.place
    return (disk, line, {
      let (i, p) = thread.counts
      return "place \(place)\nmodel \(disk.model)\nserial \(disk.serial)\nnamespace \(disk.namespace)\nsectors \(disk.sectors)\n"
        + "sector \(disk.sectorSize)\nread-only \(disk.readOnly)\nwrite-cache \(disk.writeCache)\ntransfer \(disk.chunk)\n"
        + "interrupt \(msix ? "MSI-X" : "INTx")\nrequests \(disk.requests) failures \(disk.failures)\n"
        + "interrupts \(i) polls \(p)\n"
    })
  }
}
