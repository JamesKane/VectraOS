// SPDX-License-Identifier: BSD-3-Clause

// bin/devmgr (devmgr(8), D74): finds the machine's devices, binds drivers to
// them by their match records (bootfs's etc/drivers), and runs a driver host
// per bound device, given that device and nothing more. Its launcher starts
// it with the root lease (pci/RootLease.swift), the one there is outside
// userboot, and `programs`: bootfs, from which it runs the hosts with
// system/launch/lib, so they restart by policy like any service.
//
// It reads the firmware's tables from the RSDP, loads ACPI's namespace with
// our AML interpreter, its regions over this machine (native/Machine.swift),
// and walks PCI over the MCFG's ECAM (pci/), reading only buses it decodes.
// A PCI function's host gets a lease of its own, with windows on its
// configuration space and BARs, its stream and its interrupt, which is
// severed when the host ends, the device quieted first (pci/BusManager.swift).
//
// Athanor has no lease on a platform device's DMA and no IOMMU object yet, so
// an ACPI device a driver claims is listed and refused.
//
// Hosts are started without waiting for each other's answers. devmgr serves
// its tree once each has answered or failed, or after `patience`, so what
// starts after it finds the machine's devices under their names:
//   status             a line a device: name, ids, class, driver host, state, DMA
//   about              what each driver host is, as the launcher's of a service
//   iommus             that there are none
//   enumeration        how long finding the PCI functions took
//   acpi               the tables, and how long loading and _STA took
//   cpus, thermal      ACPI's performance and thermal objects (power(8))
//   ctl                `quiesce`: every host ended and every device quiet
//   framebuffer/       the boot framebuffer: `info`, and `window`, its pages
//   hosts/             the control tree of the launcher the hosts run under
//   dev/, net/         the classes' device directories (D82), granted as /dev
//   drivers/SERVICE/   each driver host's own tree

import DevMgr
import DevMgrPCI
import Directives
import IPC
import Launch
import Node
import PCI
import Sys
import TDACPI

/// A device and what devmgr did about it.
final class Entry: @unchecked Sendable {
  let device: Device
  /// Its driver's match record, and so its program.
  let driver: DriverManifest?
  /// The PCI function its host is handed; nil for any other device.
  let function: PCIFunction?
  let service: String?
  var state: String

  init(device: Device, driver: DriverManifest?, function: PCIFunction?) {
    self.device = device
    self.driver = driver
    self.function = function
    if let driver {
      service = "\(driver.name)-" + (device.pci?.address.description ?? device.name)
    } else {
      service = nil
    }
    state = driver == nil ? "unbound" : "not started"
  }
}

/// What the tree shows, as devmgr learns it.
final class Findings: @unchecked Sendable {
  let lock = Lock()
  var entries: [Entry] = []
  var enumeration = "not yet\n"
  var acpi = "not yet\n"
  /// Once every host has been started: how many have still to answer or fail.
  var unanswered: Int?
  /// A service's state as its launcher has it, once there is one: what a
  /// host that ended since it ran is said to be.
  var launched: (@Sendable (String) -> String?)?

  var status: String {
    lock.withLock {
      var out = "", running = 0
      for e in entries {
        out += e.device.name + " " + e.device.ids + " "
        if let f = e.device.pci {
          out += hex(UInt32(f.classCode), digits: 2) + "." + hex(UInt32(f.subclass), digits: 2) + "." + hex(UInt32(f.progIF), digits: 2)
        } else {
          out += "-"
        }
        var state = e.state
        if same(state, "running") {
          running += 1
          if let service = e.service, let now = launched?(service), !same(now, "running"), !same(now, "starting") { state = now }
        }
        let bound = e.function != nil && e.driver != nil
        out += " " + (e.service ?? "-") + " " + state + " dma " + (bound ? "passthrough: no IOMMU covers it" : "-") + "\n"
      }
      if let unanswered { out += "bound \(running) unanswered \(unanswered)\n" }
      return out
    }
  }

  func set(_ e: Entry, _ state: String) { lock.withLock { e.state = state } }
  func state(_ e: Entry) -> String { lock.withLock { e.state } }
}

/// ACPI's namespace, kept after loading for what is evaluated as it is read.
final class ACPIState: @unchecked Sendable {
  let lock = Lock()
  var ns: TDACPI.Namespace
  let host: MachineHost<BusConfig>
  init(_ ns: TDACPI.Namespace, host: MachineHost<BusConfig>) {
    self.ns = ns
    self.host = host
  }
  func performanceText() -> String { lock.withLock { ns.performanceText(host: host) } }
  func thermalText() -> String { lock.withLock { ns.thermalText(host: host) } }
}

/// Gives each driver host its device as it starts, and takes it back as it ends.
final class HostBroker: DeviceBroker, @unchecked Sendable {
  let bus: BusManager
  let routes: [InterruptRoute]
  /// The bus `_PRT`'s routes are of.
  let rootBus: UInt64
  var devices: [(service: String, function: PCIFunction)] = []
  var out: [(id: UInt64, grant: DeviceGrant)] = []
  var last: UInt64 = 0

  init(_ bus: BusManager, routes: [InterruptRoute]) {
    self.bus = bus
    self.routes = routes
    rootBus = bus.pci?.ranges.first?.start ?? 0
    super.init()
  }

  /// Where the function's pin leads, by `_PRT`.
  func route(_ f: PCIFunction) -> (number: UInt64, level: Bool, activeLow: Bool)? {
    let pin = UInt8(truncatingIfNeeded: f.read(Register.interruptPin, width: 1))
    guard f.segment == 0, f.bus == rootBus else { return nil }
    for r in routes where UInt64(r.slot) == f.slot && r.pin == pin {
      let level = r.mode == .levelHigh || r.mode == .levelLow
      return (UInt64(r.gsi), level, r.mode == .levelLow || r.mode == .edgeLow)
    }
    return nil
  }

  override func grant(_ service: String, root: Bool, to domain: borrowing Handle,
                      into block: inout StartupBuilder) throws(Status) -> DeviceGranted? {
    for d in devices where same(d.service, service) {
      let g = try bus.grant(functions: [d.function], route: { self.route($0) }, to: domain.raw, into: &block)
      last += 1
      out.append((last, g))
      return DeviceGranted(id: last)
    }
    return nil
  }

  override func end(_ granted: DeviceGranted) -> Bool {
    guard let i = out.firstIndex(where: { $0.id == granted.id }) else { return true }
    return bus.end(out.remove(at: i).grant)
  }
}

/// The hosts' answers, queued by the threads that wait for them.
final class Answers: @unchecked Sendable {
  let bell: Handle
  let queue = Locked<[(id: Int, failure: String?)]>([])
  init() throws(Status) { bell = try Signal.create() }

  func post(_ id: Int, _ failure: String?) {
    queue.withLock { $0.append((id, failure)) }
    try? Signal.raise(bell, 1)
  }

  /// The next one; nil once `deadline` (0: none) has passed.
  func next(deadline: Int64) -> (id: Int, failure: String?)? {
    while true {
      if let a = queue.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return a }
      do throws(Status) { _ = try Signal.wait(bell, mask: 1, deadline: UInt64(deadline)) } catch { return nil }
    }
  }
}

@main struct DevMgrProgram {
  /// How long the tree waits for hosts that haven't answered.
  static let patience: Int64 = 10_000_000_000

  static func main() {
    let start = Startup.current
    guard let root = RootLease.taken(start) else { Process.fail("no root lease (its manifest's `resource mmio`)") }
    guard let bootfs = start.take(HandleType.info(HandleType.bootfs)) else { Process.fail("no bootfs (its manifest's `programs`)") }
    let rsdpAt = root.rsdp
    let bus = BusManager(root: root)  // devmgr's for its life

    let findings = Findings()
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { findings.status })
    tree.text("iommus", read: { "no IOMMU: DMA is passthrough\n" })
    tree.text("enumeration", read: { findings.lock.withLock { findings.enumeration } })
    tree.text("acpi", read: { findings.lock.withLock { findings.acpi } })
    tree.directory("dev")
    tree.directory("net")
    framebuffer(bus, tree)

    // ACPI: the tables, and the namespace, its regions over this machine.
    let memory = PhysicalMemory(root: bus.root)
    let ports = PortSpace(root: bus.root)
    let config = BusConfig(bus.pci)
    let host = MachineHost(
      readMemory: { memory.read($0, width: $1) }, writeMemory: { memory.write($0, width: $1, $2) },
      readPort: ports.map { p in { p.read($0, width: $1) } }, writePort: ports.map { p in { p.write($0, width: $1, $2) } },
      config: config)
    let t0 = Clock.monotonic()
    var tables: TableSet?
    if rsdpAt != 0, let bytes = memory.bytes(rsdpAt, 36), let rsdp = try? RSDP(bytes) {
      tables = try? TableSet(rsdp: rsdp, read: { memory.bytes($0, $1) })
    }
    let tablesRead = Clock.monotonic() - t0
    var acpi = ACPIResult()
    if let tables { acpi = loadNamespace(tables, host: host) } else { Log.warning("devmgr: no ACPI tables") }
    let state = acpi.namespace.map { ACPIState($0, host: host) }
    tree.text("cpus", read: { state?.performanceText() ?? "" })
    tree.text("thermal", read: { state?.thermalText() ?? "" })
    let summary = "tables read in \(tablesRead / 1000) us\n" + acpi.summary + "physical pages mapped \(memory.mappedPages)\n"
    findings.lock.withLock { findings.acpi = summary }
    for line in acpi.failures { Log.warning("devmgr: acpi: \(line)") }

    // The drivers' match records, every driver.manifest in bootfs's etc/drivers.
    let index = drivers(bootfs)
    var entries: [Entry] = []
    for f in config.functions {
      let d = Device(pci: BusConfig.identity(f))
      // A bridge is the bus's, never a driver's.
      entries.append(f.header == 0 ? entry(d, index, f) : Entry(device: d, driver: nil, function: nil))
    }
    let functions = entries.count
    for a in acpi.devices { entries.append(entry(Device(acpi: a), index, nil)) }
    let found = entries
    findings.lock.withLock {
      findings.entries = found
      findings.enumeration = "\(functions) functions, \(bus.pci?.ranges.count ?? 0) ECAM windows\n"
    }

    // Driver hosts, each a service of devmgr's own launcher.
    let broker = HostBroker(bus, routes: acpi.routes)
    for e in entries { if let service = e.service, let f = e.function { broker.devices.append((service, f)) } }
    let launcher: Launcher
    do throws(Status) { launcher = try Launcher(image: bootfs, log: nil, devices: broker) } catch {
      Process.fail("can't make a launcher: \(error.rawValue)")
    }
    launcher.log = { print("devmgr: " + $0) }
    findings.lock.withLock { findings.launched = { launcher.state(of: $0) } }
    tree.text("about", read: { DriverManifest.hostsAbout(launcher.about) })
    do throws(Status) { tree.mount("hosts", try launcher.controlChannel(), removeWhenGone: false) } catch {
      Log.warning("devmgr: no hosts: \(error.rawValue)")
    }
    // An input driver pushes its keys to kbdfs and its pointer's records to
    // the mouse service (D83): its own capability to each.
    let namespace = try? Namespace(start)
    launcher.extraStartup = { service, startup in
      for e in found {
        guard let s = e.service, same(s, service), let d = e.driver else { continue }
        guard same(d.deviceClass, "input") || same(d.deviceClass, "usb") else { return }
        if let kbin = try? namespace?.connect("/dev/kbin") { startup.mount(kbin, at: "/dev/kbin") }
        if let mousein = try? namespace?.connect("/dev/mousein") { startup.mount(mousein, at: "/dev/mousein") }
        return
      }
    }

    // `quiesce`, the launcher's before it stops the services or starts
    // another kernel: every host ended, its device quiet, and no function
    // left that masters the bus.
    let quiesced = Locked(false)
    tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
      for line in Directives.lines(text) where !line.isEmpty {
        guard same(line, "quiesce") else { throw .invalid }
        if quiesced.withLock({ let was = $0; $0 = true; return was }) { continue }
        launcher.stop()
        bus.quiesce()
        print("devmgr: quiesced")
      }
    })

    // Binding (Schedule.swift): each host started without waiting for its
    // answer, which its thread puts on `answers`.
    let answers: Answers
    do throws(Status) { answers = try Answers() } catch { Process.fail("can't make a signal") }
    var plan = BindPlan()
    var numbers = Numbering()
    var bound: [Entry] = []
    for e in entries {
      guard let driver = e.driver, let service = e.service else { continue }
      guard e.function != nil else {
        findings.set(e, "refused: the kernel grants no platform device")
        print("devmgr: \(service): refused: the kernel grants no platform device")
        continue
      }
      let id = plan.add(waits: [])
      bound.append(e)
      numbers.add(id, driver.numberFamilies)
    }
    func settle(_ id: Int, serves: [Bool]?) {
      guard plan.end(id, ok: serves != nil) else { return }
      numbers.answered(id, serves: serves ?? [])
    }
    while let next = plan.take() {
      let id = next.id, e = bound[id]
      guard let driver = e.driver, let service = e.service else { continue }
      if quiesced.withLock({ $0 }) {
        findings.set(e, "not bound: quiesced")
        settle(id, serves: nil)
        continue
      }
      let said = DriverManifest.about(describe: driver.describe, deviceClass: driver.deviceClass, ids: e.device.ids)
      let manifest = "service \(service)\nprogram \(driver.name)\nstack 64\ndescribe \(said)\nexport\nrestart on-failure\n"
      findings.set(e, "starting")
      do throws(LaunchError) {
        try launcher.startUnawaited((path: "devmgr/\(service)", text: manifest)) { failure in answers.post(id, failure?.description) }
      } catch {
        findings.set(e, "failed")
        print("devmgr: \(service): \(error.description)")
        settle(id, serves: nil)
      }
    }
    print("devmgr: \(functions) PCI functions, \(acpi.devices.count) ACPI devices; \(bound.count) to bind")

    // The names a host's device takes, each once every host before it that
    // may take one of the same family has answered: in bind order.
    func mountNumbered() {
      for name in numbers.take() {
        let e = bound[name.id]
        guard let service = e.service, !quiesced.withLock({ $0 }) else { continue }
        let at = name.family.prefix + "\(name.number)"
        do throws(LaunchError) {
          try launcher.mount(service, name.family.subpath.isEmpty ? [] : [name.family.subpath], in: tree, at: at)
          print("devmgr: \(service) is \(at)")
        } catch {
          findings.set(e, "failed")
          print("devmgr: \(service): \(error.description)")
        }
      }
    }
    var serving = false
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    let exportRaw = export.release()  // `serve`'s, called once
    func serve() {
      serving = true
      do throws(Status) {
        try tree.serve(Handle(raw: exportRaw))
        _ = try Thread.spawn { _ = try? dispatcher.run() }.release()
      } catch {
        Process.fail("can't serve: \(error.rawValue)")
      }
    }
    let deadline = Clock.monotonic() + patience
    var saidBound = false
    while true {
      mountNumbered()
      let unanswered = plan.unanswered
      findings.lock.withLock { findings.unanswered = unanswered }
      if unanswered == 0, !saidBound {
        saidBound = true
        var running = 0
        for e in bound where same(findings.state(e), "running") { running += 1 }
        print("devmgr: bound \(running) unanswered 0")
      }
      if unanswered == 0 || Clock.monotonic() >= deadline, !serving {
        if unanswered > 0 { Log.warning("devmgr: serving, with \(unanswered) drivers still to answer") }
        serve()
      }
      guard let a = answers.next(deadline: serving ? 0 : deadline) else { continue }
      let e = bound[a.id]
      guard let service = e.service else { continue }
      if let why = a.failure {
        findings.set(e, "failed")
        print("devmgr: \(service): \(why)")
        settle(a.id, serves: nil)
        continue
      }
      do throws(LaunchError) {
        try launcher.mount(service, [], in: tree, at: "drivers/\(service)")
        var serves: [Bool] = []
        for family in e.driver?.numberFamilies ?? [] {
          if family.probe.isEmpty {
            serves.append(true)
            continue
          }
          var client = try launcher.open(service)
          serves.append((try? client.open(family.probe)) != nil)
        }
        findings.set(e, "running")
        settle(a.id, serves: serves)
      } catch {
        findings.set(e, "failed")
        print("devmgr: \(service): \(error.description)")
        settle(a.id, serves: nil)
      }
    }
  }

  /// `d` with the driver the index has for it.
  static func entry(_ d: Device, _ index: DriverIndex, _ f: PCIFunction?) -> Entry {
    switch index.match(d) {
    case .driver(let i): return Entry(device: d, driver: index.drivers[i], function: f)
    case .none: return Entry(device: d, driver: nil, function: f)
    case .ambiguous(let names):
      let e = Entry(device: d, driver: nil, function: f)
      var said = "ambiguous:"
      for n in names { said += " " + n }
      e.state = said
      return e
    }
  }

  /// bootfs's etc/drivers, as the index.
  static func drivers(_ image: borrowing Handle) -> DriverIndex {
    let bootfs: Bootfs
    do throws(Status) { bootfs = try Bootfs.map(image.raw, me: Process.own) } catch { Process.fail("can't read bootfs") }
    guard let file = bootfs.find("etc/drivers") else {
      Log.warning("devmgr: no etc/drivers in the boot image: no device is bound")
      return DriverIndex(drivers: [])
    }
    let text = String(decoding: bootfs.bytes(offset: file.offset, length: file.length), as: UTF8.self)
    do throws(IndexError) { return try DriverIndex(text: text, file: "etc/drivers") } catch { Process.fail(error.description) }
  }

  /// `framebuffer/`, where the firmware left one: its description, and a
  /// window over its pages.
  static func framebuffer(_ bus: BusManager, _ tree: NodeTree) {
    guard let fb = try? Lease.framebuffer(raw: bus.root) else { return }
    let base = fb.base & ~4095
    let length = ((fb.base + fb.stride * fb.height * 4 + 4095) & ~4095) - base
    let made = sys(Call.lease, 1, bus.root, base, length)
    guard made.status == 0 else { return }
    let described = fb.described + "\n"
    tree.text("framebuffer/info", read: { described })
    tree.memory("framebuffer/window", window: Handle(raw: made.r1), size: length)
  }
}
