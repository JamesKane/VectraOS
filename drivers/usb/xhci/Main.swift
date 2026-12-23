// SPDX-License-Identifier: BSD-3-Clause

// bin/xhci (xhci(3)): an xHCI USB host controller's driver host, on PCI,
// as an ACPI platform device (PNP0D10), or as a devicetree's DWC3 (the
// SpacemiT K1's), whose clocks, resets, supply and PHYs it turns on
// through their providers and whose core it makes a host (DWC3.swift)
// before its xHCI is touched. It takes the controller from
// firmware (Controller.swift) in memory its Stream reaches, uncached when
// devmgr says its DMA isn't coherent (`--noncoherent`, from _CCA), on its
// interrupt (MSI-X where it has it, else its INTx or GSI), and runs the
// USB bus on a thread of its own (drivers/usb/bus, over Host.swift): hubs, and HID's boot keyboards
// and mice, whose keys go to the /dev/kbin and pointer records to the
// /dev/mousein devmgr mounted for it (D83). A mass storage stick (USB's
// Bulk-Only Transport and SCSI, drivers/usb/lib/Mass.swift, run by the bus's
// thread) is the one removable disk of the unit it serves at `sd`, which
// devmgr binds at /dev/sdU<n> (sd(3)): its medium comes and goes with the
// stick. Its tree: `sd` and `status`.

import DriverHost
import IPC
import Node
import Sd
import Sys

@main struct XHCIDriver {
  static func main() {
    let start = Startup.current
    var resources = DeviceResources(take: { start.take($0)?.release() })
    let noncoherent = start.args.contains { $0.utf8.elementsEqual("--noncoherent".utf8) }
    let counts = BusCounts()
    let pollSetting = PollSetting()
    var lines: [String] = []
    let dispatcher: IPCDispatcher
    do throws(Status) {
      dispatcher = try IPCDispatcher()
    } catch {
      Process.exit(code: 1)
    }
    let tree = NodeTree(dispatcher: dispatcher)
    var sticks: StickSlot?
    let namespace = try? Namespace(start)
    let links = namespace?.readText("/dev/dt/links").map { ProvidedLink.parse($0) }
    do throws(Status) {
      guard let bti = resources.takeBTI() else { throw Status.notFound }
      let regs: Registers
      let interrupt: Handle
      var message = false
      if let ns = namespace, let links {
        interrupt = try resources.interrupt()
        lines.append("dt, interrupt \(try resources.interruptNumber())")
        try DWC3Host.links(ns, links, &lines)
        regs = try resources.map(bar: 0)
        try DWC3Host.core(regs, DWC3(node: ns.readText("/dev/dt/node") ?? ""), &lines)
      } else if let config = try? resources.mapConfig() {
        // Memory decoding and bus mastering on (a warm boot's devmgr
        // turned bus mastering off, D101).
        config.store16(4, config.load16(4) | 0x6)
        let irq = try PCIInterrupt(resources, config: config)
        interrupt = try resources.interrupt()
        message = irq.msix
        lines.append("pci, \(irq.msix ? "MSI-X" : "INTx")")
        regs = try resources.map(bar: 0)
      } else {
        interrupt = try resources.interrupt()
        lines.append("acpi, interrupt \(try resources.interruptNumber())")
        regs = try resources.map(bar: 0)
      }
      if noncoherent { lines.append("DMA not cache coherent: its memory uncached") }
      // Before the machine goes, or its device's power: no more transfers, so no more DMA. From before the controller is touched, which
      // firmware may have left running. One that doesn't halt is not said to have: the host ends without an answer.
      let halt = Halt(try resources.map(bar: 0))
      HostShutdown.shared.add("the controller halted") {
        guard halt.stop() else {
          Log.warning("xhci: told to stop: the controller runs on")
          Process.exit(code: 1)
        }
        print("xhci: told to stop: the controller is halted")
      }
      let hc = try Controller(regs, memory: PinnedMemory(bti: bti, coherent: !noncoherent),
                              interrupt: try InterruptPort(interrupt), message: message, halt: halt)
      lines.append(hc.description)
      lines.append("legacy handoff: \(hc.handoff)")

      // Where keys and the pointer's records go: devmgr mounted both.
      var kbin: UInt64 = 0, mousein: UInt64 = 0
      if let h = try? namespace?.connect("/dev/kbin") { kbin = h.release() }
      if let h = try? namespace?.connect("/dev/mousein") { mousein = h.release() }
      if kbin == 0 { lines.append("no /dev/kbin: keys go nowhere") }
      if mousein == 0 { lines.append("no /dev/mousein: the pointer goes nowhere") }
      // The one disk a stick is: its unit on a dispatcher of its own, since
      // the tree waits on its thread for a mount's answers.
      let disks = try IPCDispatcher()
      let unit = SdUnit(dispatcher: disks)
      _ = try Thread.spawn { disks.run() }.release()
      _ = tree.mount("sd", try unit.channel())
      let slot = StickSlot(unit)
      sticks = slot
      hc.poll = pollSetting
      let bus = Bus(XHCIHost(hc), counts: counts, kbin: kbin, mousein: mousein, sink: slot)
      _ = try Thread.spawn { bus.run() }.release()
    } catch {
      lines.append("FAILED: status \(error.rawValue)")
    }
    let head = lines.joined(separator: "\n") + "\n"
    print("xhci: " + lines.joined(separator: "; "))

    do throws(Status) {
      tree.text("ctl", read: { "poll \(pollSetting.ms)\n" }, write: { (text: String) throws(NodeError) in
        for line in text.utf8.split(separator: 0x0A).map({ String(decoding: $0, as: UTF8.self) }) {
          let words = line.utf8.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
          guard words.count == 2, words[0].utf8.elementsEqual("poll".utf8), let ms = Int(words[1]), ms >= 0, ms <= 10_000 else { throw .invalid }
          pollSetting.lock.withLock { pollSetting.ms = ms }
        }
      })
      let slot = sticks
      tree.text("status", read: {
        counts.lock.withLock {
          head + (counts.ready ? "bus ready\n" : "bus starting\n") + counts.devices.map { $0 + "\n" }.joined()
            + "keys to kbdfs \(counts.keys), refused \(counts.keysRefused)\n"
            + "pointer reports to mouse \(counts.reports), refused \(counts.reportsRefused)\n"
            + (slot.map { $0.status } ?? "")
            + "transfer errors \(counts.transferErrors), attach failures \(counts.attachFailures)\n"
            + "interrupts \(counts.interrupts)\n"
            + counts.diagnostics.map { $0 + "\n" }.joined()
            + (counts.writing.map { "bus thread is writing \($0)\n" } ?? "")
        }
      })
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.exit(code: 1)
    }
    _ = consume resources
  }
}

/// A devicetree's DWC3, made ready for its xHCI.
enum DWC3Host {
  /// Its clocks on and its resets pulsed (asserted for 2 ms, as a warm
  /// boot may have left it running), its
  /// supply on (the board's VBUS), then its PHYs on, the USB 2 one first,
  /// each by the provider its link names.
  static func links(_ ns: Namespace, _ links: [ProvidedLink], _ lines: inout [String]) throws(Status) {
    func say(_ l: ProvidedLink, _ command: String) throws(Status) {
      guard !l.provider.isEmpty else {
        lines.append("no provider runs for its \(l.kind) \(l.name.isEmpty ? "-" : l.name)")
        throw Status.notFound
      }
      guard ns.writeText("/dev/provider/\(l.provider)/ctl", command + "\n") else {
        lines.append("\(l.provider) refused `\(command)`")
        throw Status.io
      }
    }
    let resets = links.filter { $0.isKind("reset") }
    for l in links where l.isKind("clock") { try say(l, l.enabling ?? "") }
    for l in resets { try say(l, "reset \(l.cells.first ?? 0) assert") }
    sleep(until: Clock.monotonic() + 2_000_000)
    for l in resets { try say(l, l.enabling ?? "") }
    for l in links where l.isKind("supply") { try say(l, "on") }
    let phys = links.filter { $0.isKind("phy") }
    for l in phys.filter({ $0.name.utf8.elementsEqual("usb2-phy".utf8) })
      + phys.filter({ !$0.name.utf8.elementsEqual("usb2-phy".utf8) })
    {
      try say(l, l.enabling ?? "")
    }
    lines.append("\(phys.count) PHYs on")
  }

  /// Its core a host's, its PHY interfaces as its node says.
  static func core(_ regs: borrowing Registers, _ dwc3: DWC3, _ lines: inout [String]) throws(Status) {
    let id = regs.load32(DWC3.gsnpsid)
    guard DWC3.isCore(id) else {
      lines.append("no DWC3 core: GSNPSID 0x\(String(id, radix: 16))")
      throw Status.notSupported
    }
    regs.store32(DWC3.gctl, dwc3.gctl(regs.load32(DWC3.gctl)))
    regs.store32(DWC3.gusb3pipectl, dwc3.usb3(regs.load32(DWC3.gusb3pipectl)))
    regs.store32(DWC3.gusb2phycfg, dwc3.usb2(regs.load32(DWC3.gusb2phycfg)))
    lines.append("DWC3 core 0x\(String(id, radix: 16)), a host")
  }
}

/// The sd(3) disk a stick is: requests go to the bus's thread, which runs
/// them a piece at a time and answers each as it ends.
final class StickDisk: Disk, @unchecked Sendable {
  let storage: MassStorage

  init(_ storage: MassStorage) { self.storage = storage }

  var name: String { storage.name }
  var sectors: UInt64 { storage.sectors }
  var sectorSize: Int { storage.sectorSize }
  var readOnly: Bool { storage.readOnly }

  static func failure(_ e: SCSIError?) -> NodeIPC.NodeError? {
    switch e {
    case nil: nil
    case .protect?: .denied
    case .invalid?, .notSupported?: .invalid
    case .io?, .noMedium?, .gone?: .io
    }
  }

  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    storage.submit(unsafe MassRequest(op == .read ? .read : .write, sector: sector, buffer: data.bytes) { done(Self.failure($0)) })
  }

  /// The bus's thread owns the controller, and times each of its
  /// transfers out itself: nothing to reset from here.
  func reset() {
    Log.warning("xhci: \(storage.name): a request unanswered: the bus's transfers have their own timeouts")
  }

  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    storage.submit(unsafe MassRequest(.flush, sector: 0, buffer: UnsafeMutableRawBufferPointer(start: nil, count: 0)) {
      done(Self.failure($0))
    })
  }
}

/// Where a stick goes: the unit's one disk. A second stick on the bus has
/// no disk, and says so in the status.
final class StickSlot: MassSink, @unchecked Sendable {
  let unit: SdUnit
  let lock = Lock()
  var current: MassStorage?
  var seen = 0, refused = 0

  init(_ unit: SdUnit) { self.unit = unit }

  func appeared(_ storage: MassStorage) -> Bool {
    let taken = lock.withLock { () -> Bool in
      seen += 1
      guard current == nil else {
        refused += 1
        return false
      }
      current = storage
      return true
    }
    guard taken else { return false }
    // Its table is read through requests the bus's thread runs: not here.
    let slot = self
    let started = (try? Thread.spawn {
      slot.unit.change(to: StickDisk(storage), while: { slot.lock.withLock { slot.current === storage } })
    })?.release()
    if started == nil { gone(storage) }
    return started != nil
  }

  func gone(_ storage: MassStorage) {
    let was = lock.withLock { () -> Bool in
      guard current === storage else { return false }
      current = nil
      return true
    }
    if was { unit.change(to: nil) }
  }

  var status: String {
    lock.withLock {
      var text = "sticks seen \(seen), without a disk \(refused)\n"
      if let s = current {
        text += "disk: \(s.name), \(s.sectors) sectors of \(s.sectorSize)\(s.readOnly ? ", read only" : "")\n"
        text += "disk: \(s.summary)\n"
      } else {
        text += "disk: no stick\n"
      }
      return text
    }
  }
}
