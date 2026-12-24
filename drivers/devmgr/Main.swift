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
// severed when the host ends; then the function is stopped
// (pci/FunctionStop.swift).
//
// An ACPI device's host gets windows on its registers and a line on each of its
// interrupts, and its Stream if its record says what its DMA reaches
// (Streams.swift): there is no IOMMU. The Stream has a lease of its own, which
// outlives the host until its device has stopped. A device whose record says
// `power-up graph` is turned on first (Power.swift), and one whose links name
// other devices waits for their hosts.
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
//   power              each device devmgr has turned on, or failed to
//   framebuffer/       the boot framebuffer: `info`, and `window`, its pages
//   hosts/             the control tree of the launcher the hosts run under
//   dev/, net/         the classes' device directories (D82), granted as /dev
//   drivers/SERVICE/   each driver host's own tree

import DevMgr
import DevMgrPCI
import Directives
import DriverHost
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
  /// How many ended hosts of a service left memory its device may write.
  var kept: (@Sendable (String) -> Int)?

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
        var dma = "-"
        if let driver = e.driver {
          dma = e.function != nil ? "passthrough: no IOMMU covers it" + (driver.addressBits < 52 ? ", below 0x" + String(UInt64(1) << driver.addressBits, radix: 16) : "") : StreamReach.of(driver).note
          if let service = e.service, let n = kept?(service), n > 0 { dma += ", \(n) ended hosts' memory kept" }
        }
        out += " " + (e.service ?? "-") + " " + state + " dma " + dma + "\n"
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
  /// The power resources devmgr has turned on, and for whom.
  var use = ResourceUse()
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
  var devices: [(service: String, function: PCIFunction, dmaBits: UInt32)] = []
  /// The platform devices, by their hosts' services.
  var platform: [(service: String, device: Device.ACPIDevice, driver: DriverManifest)] = []
  var given: [(id: UInt64, service: String, grant: DeviceGrant)] = []
  /// The Streams of hosts that have ended. Read by `status` too.
  let kept = Locked(KeptStreams())
  var last: UInt64 = 0
  /// What tells the hosts to stop their devices.
  let notices = Notices()
  /// Resets a service's platform device, or cuts its power: whether it has stopped.
  var stop: ((String) -> Bool)?
  /// Whether a service that has answered says it works: its `status` has no `FAILED`.
  var sound: ((String) -> Bool)?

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
    if notices.stopping.withLock({ $0 }) { throw .revoked }
    for d in devices where same(d.service, service) {
      let g = try bus.grant(functions: [d.function], route: { self.route($0) }, dmaBits: d.dmaBits, to: domain.raw, into: &block)
      last += 1
      given.append((last, service, g))
      notices.add(last, service, stream: g.stream != 0, to: domain.raw, into: &block)
      return DeviceGranted(id: last)
    }
    for p in platform where same(p.service, service) {
      let g = try bus.grant(platform: Self.described(p.device), lines: Self.lines(p.device), reach: Self.stream(p.driver), to: domain.raw, into: &block)
      last += 1
      given.append((last, service, g))
      notices.add(last, service, stream: g.stream != 0, to: domain.raw, into: &block)
      return DeviceGranted(id: last)
    }
    return nil
  }

  /// What its host is told of `d`: its own ranges, then those of the devices
  /// linked to it, as `barRoles` numbers them.
  static func described(_ d: Device.ACPIDevice) -> GrantedFunction {
    var f = GrantedFunction(path: d.path, hid: d.hid ?? "")
    for r in d.resources {
      if case .mmio(let base, let size) = r, f.bars.count < 8 { f.bars.append(GrantedFunction.Window(bar: f.bars.count, base: base, size: size)) }
    }
    for l in d.linked where f.bars.count < 6 { f.bars.append(GrantedFunction.Window(bar: f.bars.count, base: l.base, size: l.size)) }
    for l in lines(d) {
      if case .none = f.interrupt { f.interrupt = .wired(number: l.number, refusal: 0) } else { f.more.append(l.number) }
    }
    return f
  }

  static func lines(_ d: Device.ACPIDevice) -> [(number: UInt64, level: Bool, activeLow: Bool)] {
    var out: [(number: UInt64, level: Bool, activeLow: Bool)] = []
    for r in d.resources {
      if case .interrupt(let n, let mode) = r, out.count < 8 {
        out.append((UInt64(n), mode == .levelHigh || mode == .levelLow, mode == .levelLow || mode == .edgeLow))
      }
    }
    return out
  }

  static func stream(_ driver: DriverManifest) -> PlatformStream {
    switch StreamReach.of(driver) {
    case .none: return .none
    case .all: return .all
    case .window(let w): return .window(base: w.base, size: w.size, busBase: w.busBase)
    }
  }

  /// `service`'s host has answered, its device quieted first (driver(6)):
  /// what earlier hosts left attached is let go.
  /// Unless it says it failed: then its device may not have been quieted.
  func ready(_ service: String) {
    guard kept.withLock({ $0.count(service) }) > 0 else { return }
    guard sound?(service) ?? false else {
      print("devmgr: \(service): ready, but not well: an ended host's memory is still kept")
      return
    }
    let leases = kept.withLock { $0.ready(service) }
    for lease in leases { _ = bus.endStream(lease) }
    print("devmgr: \(service): ready; an ended host's memory is let go")
  }

  override func end(_ granted: DeviceGranted) -> Bool {
    notices.remove(granted.id)
    guard let i = given.firstIndex(where: { $0.id == granted.id }) else { return true }
    var g = given.remove(at: i)
    // The registers first: from here nothing of the host reaches the
    // device, whose reset, if devmgr can give one, is then the last word.
    let clear = bus.endWindows(&g.grant)
    // As the machine stops the resets come later, all together (Quiesce.swift).
    let stopping = notices.stopping.withLock { $0 }
    if stopping { bus.silence(g.grant) }
    guard g.grant.stream != 0, !stopping else { return clear }
    let (stopped, said) = g.grant.functions.isEmpty ? (stop?(g.service) ?? false, "") : bus.stop(g.grant)
    for lease in kept.withLock({ $0.ended(g.service, lease: g.grant.stream, stopped: stopped) }) { _ = bus.endStream(lease) }
    print("devmgr: \(g.service): ended; " + (stopped ? "its device was reset" : "the memory its device may use is kept until its next host is ready") + said)
    return clear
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

/// Says why devmgr can't go on, and faults: an exit would free the memory the
/// devices use while they run, and at a fault the launcher resets the machine first.
func fail(_ why: String) -> Never {
  Log.error("devmgr: " + why)
  fatalError()
}

@main struct DevMgrProgram {
  /// How long the tree waits for hosts that haven't answered.
  static let patience: Int64 = 10_000_000_000

  static func main() {
    let start = Startup.current
    guard let root = RootLease.taken(start) else { fail("no root lease (its manifest's `resource mmio`)") }
    guard let bootfs = start.take(HandleType.info(HandleType.bootfs)) else { fail("no bootfs (its manifest's `programs`)") }
    let rsdpAt = root.rsdp
    let bus = BusManager(root: root)  // devmgr's for its life

    let findings = Findings()
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { fail("can't make a dispatcher") }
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
    for e in entries {
      guard let service = e.service, let driver = e.driver else { continue }
      if let f = e.function { broker.devices.append((service, f, driver.addressBits)) } else if let d = e.device.acpi { broker.platform.append((service, d, driver)) }
    }
    findings.lock.withLock { findings.kept = { service in broker.kept.withLock { $0.count(service) } } }
    let firmware = FirmwareFiles(bootfs), acpiFiles = ACPIFiles(state)
    let launcher: Launcher
    do throws(Status) { launcher = try Launcher(image: bootfs, log: nil, devices: broker) } catch {
      fail("can't make a launcher: \(error.rawValue)")
    }
    // Not each host's end as the machine stops: `quiesced` says it for all.
    launcher.log = { if !broker.notices.stopping.withLock({ $0 }) { print("devmgr: " + $0) } }
    // The drivers' levels (croi.log=), which the launcher that started this one handed on.
    launcher.logSpecs = LogSpec.specs(in: Startup.current.environment)
    broker.sound = { service in
      guard var tree = try? launcher.open(service), let status = try? tree.readText("status") else { return false }
      return !DriverManifest.failed(status)
    }
    launcher.readied = { broker.ready($0) }
    findings.lock.withLock { findings.launched = { launcher.state(of: $0) } }
    tree.text("about", read: { DriverManifest.hostsAbout(launcher.about) })
    do throws(Status) { tree.mount("hosts", try launcher.controlChannel(), removeWhenGone: false) } catch {
      Log.warning("devmgr: no hosts: \(error.rawValue)")
    }
    let power = DevicePower(launcher, state)
    // A device that runs a program of its own (a GPU's MCU) isn't known to have stopped by the pulse: its memory is kept until
    // its next host, which stops it through its registers, is ready.
    broker.stop = { service in
      let reset = power.stop(service)
      for e in found where e.driver?.ownMMU ?? false { if let s = e.service, same(s, service) { return false } }
      return reset
    }
    power.notices = broker.notices
    power.changed = { service, state in for e in found { if let s = e.service, same(s, service) { findings.set(e, state) } } }
    tree.text("power", read: { power.text })

    // An input driver pushes its keys to kbdfs and its pointer's records to
    // the mouse service (D83): its own capability to each.
    let namespace = try? Namespace(start)
    // One id for the whole boot: the one devmgr was started with.
    if let id = namespace?.getenv("BOOT") { launcher.boot = id }
    let units = displayPairs(found)
    launcher.extraStartup = { service, startup in
      for (i, e) in found.enumerated() {
        guard let s = e.service, same(s, service), let d = e.driver else { continue }
        // The SCMI agent's tree, for a device with clocks or power of its.
        if e.device.acpi?.usesSCMI == true, let scmi = power.agent.withLock({ $0 }), !same(scmi, service) {
          do throws(LaunchError) { try launcher.mount(scmi, [], into: startup, at: "/dev/scmi", for: service) } catch {
            print("devmgr: \(service): no /dev/scmi: \(error.description)")
          }
        }
        firmware.give(service, d, startup)
        let provider = { @Sendable (path: String) -> String? in providerOf(found, path).flatMap { found[$0].service } }
        if let d = e.device.acpi { acpiFiles.give(service, d, startup, provider: provider) }
        // Its providers' trees (Links.swift), each started before it; a display engine's transmitter's; and a transmitter's engine's
        // files, as its registers can be read only while the engine is on.
        func reach(_ other: String, _ at: String) {
          do throws(LaunchError) { try launcher.mount(other, [], into: startup, at: at, for: service) } catch {
            print("devmgr: \(service): no \(at): \(error.description)")
          }
        }
        var mounted: [String] = []
        for l in e.device.acpi?.links ?? [] {
          guard let p = provider(l.provider), !same(p, service), !mounted.contains(where: { same($0, p) }) else { continue }
          mounted.append(p)
          reach(p, "/dev/provider/" + p)
        }
        for u in units {
          if u.engine == i, let link = found[u.link].service { reach(link, "/dev/link") }
          if u.link == i, let engine = found[u.engine].service, let d = found[u.engine].device.acpi {
            acpiFiles.give(engine, d, startup, at: "/dev/engine", provider: provider)
          }
        }
        guard same(d.deviceClass, "input") || same(d.deviceClass, "usb") else { return }
        if let kbin = try? namespace?.connect("/dev/kbin") { startup.mount(kbin, at: "/dev/kbin") }
        if let mousein = try? namespace?.connect("/dev/mousein") { startup.mount(mousein, at: "/dev/mousein") }
        return
      }
    }

    // `quiesce`, the launcher's before it stops the services, restarts the
    // machine or turns it off, or starts another kernel: every host told and
    // ended, its device quiet, and no function left that masters the bus.
    let quiesced = Locked(false)
    let stopper = Stopper(launcher: launcher, notices: broker.notices, kept: { service in broker.kept.withLock { $0.count(service) } }, bus: bus, power: power)
    // The devices that may still write once that is done, for as long as devmgr runs: whoever asks again hears of them again.
    let writing = Locked<[StillWriting]>([])
    let quiesce: @Sendable () -> Void = {
      broker.notices.stopping.withLock { $0 = true }
      var hosts: [String] = [], platform: [String] = [], own: [String] = []
      for e in found {
        guard let s = e.service else { continue }
        hosts.append(s)
        if e.function == nil { platform.append(s) }
        if e.function == nil, e.driver?.ownMMU ?? false { own.append(s) }
      }
      var providers = power.providers()
      for e in found { if let s = e.service, let d = e.driver, same(d.deviceClass, "power") { providers.append(s) } }
      let done = Quiesce.run(stopper, hosts: hosts, platform: platform, own: own, providers: providers, now: { Clock.monotonic() })
      for s in done.late { Log.warning("devmgr: \(s) didn't stop its device in time: passed over") }
      launcher.stop()
      for w in done.writing where !mayRunOn(w.service) {
        Log.warning("devmgr: " + w.text)
        writing.withLock { $0.append(w) }
      }
      print("devmgr: quiesced")
    }
    // Read, it says which devices may still be writing, and what stops each.
    let still: @Sendable () -> String = {
      var out = ""
      for w in writing.withLock({ $0 }) { out += w.line }
      return out
    }
    tree.text("ctl", read: still, write: { (text: String) throws(NodeError) in
      for line in Directives.lines(text) where !line.isEmpty {
        if let command = PowerCommand.parse(line) {
          guard !quiesced.withLock({ $0 }) else { throw .denied }
          try power.transition(command)
          continue
        }
        if Ending.take(line) { continue }
        guard same(line, "quiesce") else { throw .invalid }
        // The tree has one thread, so one who asks meanwhile waits for how it went.
        if !quiesced.withLock({ let was = $0; $0 = true; return was }) { quiesce() }
        guard writing.withLock({ $0.isEmpty }) else { throw .io }
      }
    })

    // Binding (Schedule.swift): each host started without waiting for its
    // answer, which its thread puts on `answers`.
    let answers: Answers
    do throws(Status) { answers = try Answers() } catch { fail("can't make a signal") }
    var plan = BindPlan()
    var numbers = Numbering()
    var bound: [Entry] = []
    let (ordered, waits) = bindOrder(entries)
    for (k, e) in ordered.enumerated() {
      guard let driver = e.driver else { continue }
      let id = plan.add(waits: waits[k])
      bound.append(e)
      numbers.add(id, driver.numberFamilies)
    }
    func settle(_ id: Int, serves: [Bool]?) {
      guard plan.end(id, ok: serves != nil) else { return }
      numbers.answered(id, serves: serves ?? [])
    }
    // Starts each host that waits for no other's answer now.
    func startReady() { while let next = plan.take() {
      let id = next.id, e = bound[id]
      guard let driver = e.driver, let service = e.service else { continue }
      if quiesced.withLock({ $0 }) {
        findings.set(e, "not bound: quiesced")
        settle(id, serves: nil)
        continue
      }
      for f in next.failed { if let provider = bound[f].service { print("devmgr: \(service): \(provider) failed: bound without it") } }
      if driver.powerUp, let d = e.device.acpi {
        var services: [String] = []
        for l in d.links { services.append(providerOf(entries, l.provider).flatMap { same(findings.state(entries[$0]), "running") ? entries[$0].service : nil } ?? "") }
        if let why = power.up(service, d, driver, services: services) {
          findings.set(e, "failed: power-up")
          print("devmgr: \(service): not powered up: \(why)")
          settle(id, serves: nil)
          continue
        }
      }
      let said = DriverManifest.about(describe: driver.describe, deviceClass: driver.deviceClass, ids: e.device.ids)
      var manifest = "service \(service)\nprogram \(driver.name)\nstack 64\ndescribe \(said)\nexport\nrestart on-failure\n"
      if let n = driver.priority { manifest += "priority \(n)\n" }
      if let d = e.device.acpi {
        if !DMACoherence.choose(record: driver, firmware: d.hasCCA ? d.coherent : nil).coherent { manifest += "arg --noncoherent\n" }
        for r in PlatformTables.barRoles(d, firmwareCall: false) { manifest += "arg --bar=\(r.index):\(r.role)\n" }
        // The SCMI agent writes the CPUs' desired-performance registers for power(8): those `cpus` lists, and no other.
        if same(driver.deviceClass, "power"), let state { for a in CPPCGrants.arguments(cpus: state.performanceText()) { manifest += "arg \(a)\n" } }
      }
      for g in driver.writePartitions { manifest += "arg --write-partition=\(g)\n" }
      for g in driver.showPartitions { manifest += "arg --show-partition=\(g)\n" }
      findings.set(e, "starting")
      do throws(LaunchError) {
        try launcher.startUnawaited((path: "devmgr/\(service)", text: manifest)) { failure in answers.post(id, failure?.description) }
      } catch {
        findings.set(e, "failed")
        print("devmgr: \(service): \(error.description)")
        settle(id, serves: nil)
      }
    } }
    startReady()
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
    guard let export = start.export() else { fail("no export (its manifest's `export`)") }
    let exportRaw = export.release()  // `serve`'s, called once
    func serve() {
      serving = true
      do throws(Status) {
        try tree.serve(Handle(raw: exportRaw))
        _ = try Thread.spawn { _ = try? dispatcher.run() }.release()
      } catch {
        fail("can't serve: \(error.rawValue)")
      }
    }
    let deadline = Clock.monotonic() + patience
    var saidBound = false
    while true {
      startReady()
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
        if e.device.acpi != nil, let d = e.driver, same(d.deviceClass, "power") {
          power.agent.withLock { $0 = service }
          try launcher.mount(service, [], in: tree, at: "dev/scmi")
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

  /// Whether devmgr's manifest says (`arg --may-run-on=<service>`) that it is no
  /// failure to leave `service`'s device running: for a test of just that.
  static func mayRunOn(_ service: String) -> Bool {
    for a in Startup.current.args where same(a, "--may-run-on=" + service) { return true }
    return false
  }

  /// The entry whose host provides what a link names by `path`: the one there,
  /// or, where that has no driver, the one that has its registers.
  static func providerOf(_ entries: [Entry], _ path: String) -> Int? {
    guard !path.isEmpty, let i = entries.firstIndex(where: { e in e.device.acpi.map { same($0.path, path) } ?? false }) else { return nil }
    if entries[i].driver != nil { return i }
    var windows: [[UInt64]] = [], served: [Bool] = []
    for e in entries {
      var bases: [UInt64] = []
      for l in e.device.acpi?.linked ?? [] { bases.append(l.base) }
      windows.append(bases)
      served.append(e.driver != nil)
    }
    for o in Links.sharedOwners(windows: windows, served: served) where o.device == i { return o.owner }
    return nil
  }

  /// Each display engine with a driver and its transmitter with one, by their places in `entries`.
  static func displayPairs(_ entries: [Entry]) -> [(engine: Int, link: Int)] {
    func bases(_ of: String) -> (at: [Int], base: [UInt64]) {
      var out: (at: [Int], base: [UInt64]) = ([], [])
      for (i, e) in entries.enumerated() {
        guard let d = e.device.acpi, let c = e.driver?.deviceClass, same(c, of) else { continue }
        out.at.append(i)
        out.base.append(PlatformTables.firstBase(d) ?? 0)
      }
      return out
    }
    let engines = bases("display"), links = bases("link")
    var out: [(engine: Int, link: Int)] = []
    for p in PlatformTables.pairs(engines: engines.base, links: links.base) { out.append((engines.at[p.engine], links.at[p.link])) }
    return out
  }

  /// The entries with drivers in the order to start them, PCI's first, each
  /// platform device's after those its links name, after the SCMI agent
  /// if it uses that, and a display engine's after its transmitter's; and,
  /// for each, the places of those it waits for.
  static func bindOrder(_ entries: [Entry]) -> (order: [Entry], waits: [[Int]]) {
    var chosen: [Int] = []
    for i in entries.indices where entries[i].driver != nil { chosen.append(i) }
    var needs: [[Int]] = []
    let units = displayPairs(entries)
    for i in chosen {
      var on: [Int] = []
      if let d = entries[i].device.acpi {
        for l in d.links { if let p = providerOf(entries, l.provider), p != i, let k = chosen.firstIndex(of: p), !on.contains(k) { on.append(k) } }
        if d.usesSCMI {
          for (k, j) in chosen.enumerated() where j != i && entries[j].device.acpi != nil && !on.contains(k) {
            if let c = entries[j].driver?.deviceClass, same(c, "power") { on.append(k) }
          }
        }
      }
      for u in units where u.engine == i { if let k = chosen.firstIndex(of: u.link), !on.contains(k) { on.append(k) } }
      needs.append(on)
    }
    let order = Links.order(needs)
    var out: [Entry] = [], waits: [[Int]] = []
    for k in order {
      out.append(entries[chosen[k]])
      var places: [Int] = []
      for n in needs[k] { if let at = order.firstIndex(of: n) { places.append(at) } }
      waits.append(places)
    }
    return (out, waits)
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
    do throws(Status) { bootfs = try Bootfs.map(image.raw, me: Process.own) } catch { fail("can't read bootfs") }
    guard let file = bootfs.find("etc/drivers") else {
      Log.warning("devmgr: no etc/drivers in the boot image: no device is bound")
      return DriverIndex(drivers: [])
    }
    let text = String(decoding: bootfs.bytes(offset: file.offset, length: file.length), as: UTF8.self)
    do throws(IndexError) { return try DriverIndex(text: text, file: "etc/drivers") } catch { fail(error.description) }
  }

  /// `framebuffer/`, where the firmware left one: its description, and a
  /// window over its pages.
  static func framebuffer(_ bus: BusManager, _ tree: NodeTree) {
    guard let fb = try? Lease.framebuffer(raw: bus.root) else { return }
    let window: Handle
    do throws(Status) { window = try Framebuffer.window(raw: bus.root, fb) } catch {
      return Log.warning("devmgr: no window over the boot framebuffer: \(error.rawValue)")
    }
    Log.info("devmgr: the boot framebuffer's pages are \(windowType(bus.root, fb.pages.base))")
    let described = fb.described + "\n"
    tree.text("framebuffer/info", read: { described })
    tree.memory("framebuffer/window", window: window, size: fb.pages.length)
  }

  /// The memory type the kernel holds the page at `base` to, which a window is over: the one a second window there may have.
  static func windowType(_ root: UInt64, _ base: UInt64) -> String {
    func allows(_ type: WindowType) -> Bool {
      let r = sys(Call.lease, 1, root, base, 4096, type.rawValue)
      guard r.status == 0 else { return false }
      let second = Handle(raw: r.r1)
      try? Lease.destroy(second)
      return true
    }
    let device = allows(.device), combining = allows(.writeCombine), cached = allows(.cached)
    if combining && !device && !cached { return "write-combining" }
    if device && !combining && !cached { return "device memory" }
    return cached && !device && !combining ? "cached" : "of no one type"
  }
}
