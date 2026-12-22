// SPDX-License-Identifier: BSD-3-Clause

// bin/virtio-blk (D106): the block class over virtio block devices
// (Virtual I/O Device 1.2 §5.2). It opens each device it was handed, takes
// memory the device reaches through its Stream, and serves sd(3)'s
// directory (drivers/block/lib) for it, `sdF0`, `sdF1`, over VirtioDisk:
// requests start on the unit's dispatcher's thread, and the device's
// interrupt (MSI-X, else INTx: then a lost one costs a 50 ms poll) ends
// them on a thread of its own. The tree's `virtio-blk` says how each disk
// is.

import DriverHost
import IPC
import Node
import Sd
import Sys
import Virtio

@main struct VirtioBlockDriver {
  static func main() {
    let start = Startup.current
    let units: SdUnits
    do throws(Status) { units = try SdUnits(driver: "virtio-blk", letter: "F") } catch { Process.exit(code: 1) }
    // Every function's handles first: a shared pin's Line comes with one.
    var devices: [Handed] = []
    for f in DeviceResources.functions { devices.append(Handed(f)) }
    for d in devices { units.add { () throws(Status) in try d.start() } }
    guard let export = start.export() else { Process.exit(code: 2) }
    do throws(Status) { try units.serve(export) } catch { Process.exit(code: 1) }
    _ = consume devices
  }
}

/// A device this program was handed: its handles, kept while it runs.
final class Handed {
  let function: GrantedFunction
  var resources: DeviceResources

  init(_ f: GrantedFunction) {
    function = f
    resources = DeviceResources(f)
  }

  func start() throws(Status) -> (disk: Disk, line: String, status: () -> String) {
    guard let stream = resources.takeBTI() else { throw .notFound }
    let pci = try PCIDevice(resources)
    let irq = try pci.interrupt(resources)
    guard let notify = pci.notify, let isr = pci.isr else { throw .notSupported }
    let disk = try VirtioDisk(device: pci.device, notify: notify, multiplier: pci.notifyMultiplier,
                              memory: PinnedMemory(bti: stream), vector: irq.vector)
    // Its addresses are the Stream's: a device that takes them as physical
    // would read and write the wrong memory.
    guard disk.features & Feature.accessPlatform != 0 else {
      print("virtio-blk: " + function.place + ": the device bypasses the IOMMU (no ACCESS_PLATFORM)")
      throw .notSupported
    }
    let msix = irq.msix
    let thread = try InterruptThread(irq.handle, lossy: !msix) { _, ack in
      if !msix { _ = isr.read(0, width: 1) }  // INTx: the line goes down
      ack()
      disk.serviceInterrupt()
    }
    var line = function.place + ", " + String(disk.sectors) + " sectors of " + String(disk.sectorSize)
    if disk.readOnly { line += ", read-only" }
    if disk.features & Block.Feature.flush != 0 { line += ", a write cache" }
    line += msix ? ", MSI-X" : ", INTx"
    let place = function.place
    return (disk, line, {
      let (i, p) = thread.counts
      return "place \(place)\nsectors \(disk.sectors)\nsector \(disk.sectorSize)\nread-only \(disk.readOnly)\n"
        + "features \(String(disk.features, radix: 16))\ninterrupt \(msix ? "MSI-X" : "INTx")\n"
        + "requests \(disk.requests) failures \(disk.failures)\ninterrupts \(i) polls \(p)\n"
    })
  }
}
