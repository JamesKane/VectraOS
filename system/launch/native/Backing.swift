// SPDX-License-Identifier: BSD-3-Clause

// The launcher's half over Athanor: a service in a domain of its own,
// loaded from the boot image (a PIE by user/lib/loader, with the libraries
// it needs and one copy of their code; a program at a fixed address by
// Sys), an end seen by watching the domain, and what a manifest grants:
// the boot image, the log, the root lease. ../host is the other half, for the
// host's tests; each declares the same names.

import Directives
import IPC
import Loader
import Node
import Sys

/// The kinds of resource a manifest may name. Athanor has one to grant, the
/// root lease, by `mmio`: every range, interrupt and stream is made from it.
public enum ResourceKind: Sendable {
  case root, mmio, irq, ioport, smc, system

  public init?(name: String) {
    if `is`(name, "mmio") { self = .mmio } else if `is`(name, "irq") { self = .irq } else if `is`(name, "ioport") { self = .ioport }
    else if `is`(name, "smc") { self = .smc } else if `is`(name, "system") { self = .system } else { return nil }
  }
}

/// A program: its file in the boot image, or, with `memory`, a copy of another file, `path` its name.
public struct ProgramEntry: Sendable {
  public let path: String
  public let memory: ProgramMemory?
  public init(path: String, memory: ProgramMemory? = nil) {
    self.path = path
    self.memory = memory
  }
}

/// A handle held for as long as something refers to this.
final class Kept: @unchecked Sendable {
  let handle: Handle
  init(_ handle: consuming Handle) { self.handle = handle }
}

/// A thread that can be waited for: it raises a signal as it ends.
final class Worker: @unchecked Sendable {
  let done: Handle

  @discardableResult
  init(_ body: @escaping @Sendable () -> Void) throws(Status) {
    let signal = try Signal.create()
    let mine = try signal.duplicate(Rights.raise)
    done = signal
    let raw = mine.release()
    do throws(Status) {
      _ = try Thread.spawn {
        body()
        let h = Handle(raw: raw)
        try? Signal.raise(h, 1)
        _ = consume h
      }
    } catch {
      close(raw: raw)
      throw error
    }
  }

  func join() { join(deadline: 0) }
  /// Waits until `deadline` at most (0: none). The bit stays for another waiter.
  func join(deadline: Int64) {
    guard (try? Signal.wait(done, mask: 1, deadline: UInt64(max(deadline, 0)))) != nil else { return }
    try? Signal.raise(done, 1)
  }
}

/// A started program: its domain, held until nothing asks after it (the
/// domain's kernel slot goes with its last handle).
final class Instance: @unchecked Sendable {
  /// The code of an instance `kill` ended.
  static let killedCode: Int64 = 0x4b
  let domain: Handle
  /// Its file, and its code where it runs, its libraries' too.
  let program: String
  let code: [LoadedCode]

  init(_ domain: consuming Handle, program: String, code: [LoadedCode]) {
    self.domain = domain
    self.program = program
    self.code = code
  }

  @discardableResult
  func kill() -> Bool { (try? Domain.kill(domain, code: UInt64(Self.killedCode))) != nil }

  /// Whether it has ended, all of it. One that ended with the program that made it is gone from the kernel, whoever holds a handle.
  var ended: Bool {
    guard let info = try? Domain.info(domain) else { return true }
    return info.state == 2
  }

  /// Its exit code, once it has ended.
  var returnCode: Int64? {
    guard let info = try? Domain.info(domain), info.state == 2 else { return nil }
    return Int64(bitPattern: info.code)
  }

  /// Waits until it has ended.
  func waitForEnd() throws(Status) {
    guard let set = try? WaitSet.create(), (try? WaitSet.watch(set, domain, mask: 1, cookie: 1)) != nil else {
      // No room for a set to wait on: its devices are still not to be touched before it has ended.
      while !ended { sleep(until: Clock.monotonic() + 1_000_000) }
      return
    }
    var events = Events()
    while !ended { try WaitSet.wait(set, into: &events) }
  }
}

/// The supervisor's queue: keys, posted or an instance's end. It watches 62
/// instances at most (a Wait_Set's 63, less its bell).
final class EndQueue: @unchecked Sendable {
  let set: Handle
  let bell: Handle
  struct State {
    var posted: [UInt64] = []
    var watched: [(key: UInt64, instance: Instance)] = []
  }
  let state = Locked(State())

  init() throws(Status) {
    set = try WaitSet.create()
    bell = try Signal.create()
    try WaitSet.watch(set, bell, mask: 1, cookie: 0)
  }

  func post(_ key: UInt64) {
    state.withLock { $0.posted.append(key) }
    try? Signal.raise(bell, 1)
  }

  /// `key` is queued when `instance` ends.
  func watch(_ instance: Instance, _ key: UInt64) throws(Status) {
    try WaitSet.watch(set, instance.domain, mask: 1, cookie: key)
    state.withLock { $0.watched.append((key, instance)) }
    // One that ended before it was in the list is looked at now.
    try? Signal.raise(bell, 1)
  }

  /// The next key; nil once `deadline` (nil: none) has passed.
  func next(deadline: Int64?) -> UInt64? {
    var events = Events()
    while true {
      let key = state.withLock { s -> UInt64? in
        if !s.posted.isEmpty { return s.posted.removeFirst() }
        var i = 0
        while i < s.watched.count {
          if s.watched[i].instance.ended {
            let w = s.watched.remove(at: i)
            // Out of the set before its handle closes.
            try? WaitSet.watch(set, w.instance.domain, mask: 0, cookie: 0)
            return w.key
          }
          i += 1
        }
        return nil
      }
      if let key { return key }
      do throws(Status) { try WaitSet.wait(set, into: &events, deadline: UInt64(max(deadline ?? 0, 0))) } catch { return nil }
      var i = 0
      while i < events.count {
        if events.cookie(i) == 0 { _ = try? Signal.wait(bell, mask: 1, deadline: 1) }
        i += 1
      }
    }
  }
}

/// What a service keeps across its instances: the endpoint others call it
/// on (their mounts stay good over a restart), the scheduling context of its
/// `priority`, its badge on the fault endpoint, how often it has started,
/// and what its instance was handed of the hardware.
final class Place: @unchecked Sendable {
  let endpoint: Kept?
  let context: Kept?
  let faults: Handle
  var starts: UInt64 = 0
  /// The instance `starts` counts, from before its first instruction (a fault
  /// may come before the launcher has recorded it) until its end is seen.
  let running = Locked<Instance?>(nil)
  var grant: DeviceGranted?
  /// Whether an instance was given the root lease.
  var hadRoot = false
  /// The dispatcher's watch that answers calls while no instance does; 0 for none.
  var refusing: UInt64 = 0

  init(exports: Bool, priority: UInt64?, faults: borrowing Handle, number: UInt64) throws(Status) {
    endpoint = exports ? Kept(try Endpoint.create()) : nil
    if let priority {
      // Real-time (kind 0), a quantum of 2 ticks, unlimited; the launcher's own is ordinary (kind 1).
      let made = sys(Call.schedCreate, 0, priority, 2, 0, 0)
      try made.check()
      context = Kept(Handle(raw: made.r1))
    } else {
      context = nil
    }
    self.faults = try Endpoint.badge(faults, value: number)
  }

  /// A handle others call the service with.
  func client() throws(Status) -> Handle {
    guard let endpoint else { throw .badHandle }
    return try endpoint.handle.duplicate(Rights.call | Rights.grant)
  }
}

/// The way to a service's tree, for one instance of it: its endpoint, which
/// the launcher keeps. A call to an instance that hangs has no bound.
final class Export: @unchecked Sendable {
  let place: Place
  let mutex = Lock()
  var client: NodeIPC.NodeClient
  /// `ready` has returned: set and read under the launcher's lock.
  var answered = false
  /// Raised for `ready`: 1 it answered, 2 it can't, 4 the instance ended.
  let bell: Handle
  let gone = Locked(false)

  init(_ place: Place) throws(Status) {
    self.place = place
    client = NodeIPC.NodeClient(channel: try place.client())
    bell = try Signal.create()
  }

  /// Waits for the service to answer on its export: the first call to its
  /// root, on a thread of its own, since the endpoint is the launcher's and
  /// stays when the instance ends. Ends with an answer or that end.
  func ready() -> Bool {
    guard let channel = try? place.client() else { return false }
    let raw = channel.release()
    let asked = try? Worker { [self] in
      var c = NodeIPC.NodeClient(channel: Handle(raw: raw))
      var bits: UInt64 = 1
      do throws(NodeIPC.NodeClient.Failure) { _ = try c.stat(fields: 0) } catch {
        // A refusal is an answer too.
        if case .remote = error { bits = 1 } else { bits = 2 }
      }
      try? Signal.raise(bell, bits)
    }
    guard asked != nil else {
      close(raw: raw)
      return false
    }
    let bits = (try? Signal.wait(bell, mask: 7)) ?? 2
    return bits & 1 != 0 && !over
  }

  /// The instance has ended: `ready` waits for it no longer.
  func ended() {
    gone.withLock { $0 = true }
    try? Signal.raise(bell, 4)
  }
  var over: Bool { gone.withLock { $0 } }

  /// A capability for the node `names` below the service's root.
  func open(_ names: [String]) throws(NodeIPC.NodeClient.Failure) -> Handle {
    if names.isEmpty {
      do throws(Status) { return try place.client() } catch { throw .transport(error) }
    }
    mutex.lock()
    defer { mutex.unlock() }
    // An instance that ended: its capability, whose calls are refused, until
    // the next one's takes its place.
    if over { do throws(Status) { return try place.client() } catch { throw .transport(error) } }
    var path = ""
    for n in names { path += path.utf8.isEmpty ? n : "/" + n }
    return try client.open(path).takeChannel()
  }
}

/// What the launcher starts services with and grants them.
final class Backing: @unchecked Sendable {
  let bootfs: Bootfs
  let image: Handle
  /// The system log, to read; nil if the launcher was given none.
  let log: Kept?
  /// The code of the PIEs and libraries started from the boot image, one
  /// copy of each: used by one thread at a time, as `devices` is, under `lock`.
  let code: SharedCode
  let devices: DeviceBroker?
  /// What restarts the machine and samples it; nil in a launcher that can't.
  let traps: Traps?
  let lock = Lock()
  /// The endpoint every service's faults are calls on, and every program's that one starts; and that each calls to tell of what it starts.
  let faults: Handle
  let crashes = CrashRecords()
  /// The programs the services have started.
  let started = StartedPrograms()
  /// /proc, once a manifest has asked for it.
  let proc = Locked<ProcTree?>(nil)
  let sampler = Sampler()
  let uploads = WarmImages()

  init(image: consuming Handle, log: consuming Handle?, devices: DeviceBroker?, traps: Traps?) throws(Status) {
    bootfs = try Bootfs.map(image.raw, me: Process.own)
    code = try SharedCode(image: image.raw)
    self.image = image
    if let log { self.log = Kept(log) } else { self.log = nil }
    self.devices = devices
    self.traps = traps
    faults = try Endpoint.create()
  }
}

/// A line of the launcher's own.
func note(_ text: String) { Log.write("athanor: launcher: " + text + "\n") }

/// A call on Athanor has no time limit: a client the launcher hands out waits
/// for as long as the service takes.
func bound(_ client: inout NodeIPC.NodeClient) {}

extension Launcher {
  /// A launcher of the boot image's programs: `bin/NAME` by its name, and any
  /// file by its path. `log` is what `debuglog` grants, `devices` hands out
  /// the hardware, and with `traps` it can restart the machine and sample it.
  public convenience init(image: consuming Handle, log: consuming Handle?, devices: DeviceBroker? = nil,
                          traps: Traps? = nil) throws(Status) {
    let backing = try Backing(image: image, log: log, devices: devices, traps: traps)
    var programs: [(name: String, entry: ProgramEntry)] = []
    for f in backing.bootfs.files(prefix: "bin/") {
      programs.append((String(decoding: Array(f.name.utf8.dropFirst(4)), as: UTF8.self), ProgramEntry(path: f.name)))
      programs.append((f.name, ProgramEntry(path: f.name)))
    }
    for f in backing.bootfs.files(prefix: "athanor/") { programs.append((f.name, ProgramEntry(path: f.name))) }
    try self.init(programs: programs, backing: backing)
  }

  /// The manifests of the boot image: `etc/manifests/*.manifest`.
  public func manifests() -> [(path: String, text: String)] {
    var out: [(path: String, text: String)] = []
    let suffix = Array(".manifest".utf8)
    for f in backing.bootfs.files(prefix: "etc/manifests/") where Array(f.name.utf8.suffix(suffix.count)).elementsEqual(suffix) {
      out.append((f.name, String(decoding: backing.bootfs.bytes(offset: f.offset, length: f.length), as: UTF8.self)))
    }
    return out
  }

  /// The thread that takes the services' faults.
  func startBacking() { _ = try? Worker { [self] in watchFaults() } }

  func place(_ m: Manifest, index: Int) throws(Status) -> Place {
    try Place(exports: m.exports, priority: m.priority, faults: backing.faults, number: UInt64(index + 1))
  }

  /// The number `about` gives `s`: its domain's task number, 0 when it isn't running.
  func number(_ s: Service) -> UInt64? {
    guard let i = s.instance else { return 0 }
    return Self.task(i.domain.raw)
  }

  /// The task number of a Domain handle, 0 if it has none.
  static func task(_ domain: UInt64) -> UInt64 {
    let info = sys(Call.capInfo, domain)
    return info.status == 0 ? info.r3 : 0
  }

  /// The export of an instance about to start; `spawn` gives it the serving end.
  func export(_ s: Service, into startup: Startup) throws(Status) -> Export { try Export(s.place) }

  /// `g`, a mount of `export`'s service, in `startup`: a whole tree is the
  /// service's own endpoint, good over its restarts; a node below it goes
  /// through its forwarder, which the launcher points at each new instance.
  func mount(_ g: Manifest.Grant, of export: Export, through forwarder: consuming Handle,
             into startup: Startup) throws(NodeIPC.NodeClient.Failure) {
    if g.subpath.isEmpty {
      startup.mount(try export.open([]), at: g.path, g.placement, create: g.create)
    } else {
      startup.mount(forwarder, at: g.path, g.placement, create: g.create)
    }
  }

  /// `channel` at `path` in `startup`: its forwarder, as above.
  func mount(_ channel: consuming Handle, at path: String, through forwarder: consuming Handle, into startup: Startup) {
    startup.mount(forwarder, at: path)
  }

  /// Whether what `m` asks to be granted is there to grant.
  func checkGrantable(_ m: Manifest) throws(LaunchError) {
    for r in m.resources {
      guard case .mmio = r.kind, backing.devices?.hasRoot == true else {
        throw m.error(r.line, "no resource to grant: 'resource mmio' is the root lease, which one service holds")
      }
    }
    let none: [(Int, String)] = [
      (m.jobsLine, "jobs"), (m.tracingLine, "tracing resource"), (m.infoLine, "info resource"), (m.profileLine, "profile resource"),
      (m.gpuPriorityLine, "GPU priority resource"), (m.cpuControlLine, "CPU resource"), (m.powerLine, "power resource"),
      (m.iommuLine, "IOMMU resource"), (m.msiLine, "MSI resource"), (m.reloadLine, "VMEX resource"), (m.bootDataLine, "boot data"),
      (m.noteGroupLine, "note groups"),
    ]
    for (line, what) in none where line != 0 { throw m.error(line, "no " + what + " to grant") }
    if m.clockLine != 0, (try? backing.traps?.raw(Traps.clock)) == nil { throw m.error(m.clockLine, "no clock to grant") }
    if m.debuglogLine != 0 && backing.log == nil { throw m.error(m.debuglogLine, "no debuglog to grant") }
  }

  /// Starts `entry` for `s`: a domain of its own, given what `startup` holds
  /// and its manifest grants.
  func spawn(_ s: Service, _ entry: ProgramEntry, _ startup: Startup) throws(LaunchError) -> Instance {
    let m = s.manifest, place = s.place
    extraStartup?(m.service, startup)
    backing.lock.lock()
    defer { backing.lock.unlock() }
    let child = try load(entry, m, sched: place.context?.handle.raw ?? Process.sched)
    let made = Instance(Handle(raw: child.domain), program: entry.path, code: child.code)
    do throws(Status) {
      try Domain.bindFaults(made.domain, to: place.faults)
      place.starts += 1
      var block = StartupBuilder()
      block.args = startup.args
      block.environment = startup.environment
      block.names = startup.names
      block.directory = startup.directory
      block.add(HandleType.epoch, raw: place.starts)
      block.add(HandleType.launcher, raw: try child.give(place.faults.raw, rights: Rights.call.bits))
      for info in startup.infos {
        guard let handle = startup.take(info) else { continue }
        block.add(info & 0xffff, argument: info >> 16, raw: try child.give(handle.raw, rights: (Rights.call | Rights.grant).bits))
      }
      if let endpoint = place.endpoint {
        // Under both of its types: a program made for one endpoint takes `user0`.
        let serving = (Rights.reply | Rights.manage).bits
        block.add(HandleType.export, raw: try child.give(endpoint.handle.raw, rights: serving))
        block.add(HandleType.user0, raw: try child.give(endpoint.handle.raw, rights: serving))
      }
      if m.programsLine != 0 || m.librariesLine != 0 || m.bootfsLine != 0 {
        block.add(HandleType.bootfs, raw: try child.give(backing.image.raw, rights: (Rights.mapRead | Rights.grant).bits))
      }
      if m.debuglogLine != 0, let log = backing.log {
        block.add(HandleType.log, raw: try child.give(log.handle.raw, rights: Rights.mapRead.bits))
      }
      if m.clockLine != 0, let traps = backing.traps {
        block.add(HandleType.clock, raw: try child.give(try traps.raw(Traps.clock), rights: Rights.invoke.bits))
      }
      // After the mounts: a device's argument counts `names` from 0.
      if let devices = backing.devices {
        place.grant = try devices.grant(m.service, root: !m.resources.isEmpty, to: made.domain, into: &block)
        if !m.resources.isEmpty { place.hadRoot = true }
      }
      place.running.withLock { $0 = made }
      // A launcher that one started (devmgr's, of its driver hosts) tells that one what it starts, as every program does: so /proc and a trace
      // have the drivers. Their faults stay this launcher's.
      _ = ProgramCall.tell(child.domain, ProgramCall.bytes(entry.path), child.code)
      try child.start(block)
    } catch {
      made.kill()
      endGrant(s)
      throw LaunchError("status \(error.rawValue)")
    }
    return made
  }

  /// The program loaded into a new domain, not yet started.
  private func load(_ entry: ProgramEntry, _ m: Manifest, sched: UInt64) throws(LaunchError) -> Spawned {
    let authority: UInt64 = m.mintsCode ? 3 : 1
    if let memory = entry.memory { return try load(memory, entry.path, m, sched: sched, authority: authority) }
    let bootfs = backing.bootfs
    guard let file = bootfs.find(entry.path) else { throw LaunchError("no program '\(entry.path)'") }
    let bytes = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(bootfs.base + file.offset))!, byteCount: Int(file.length))
    if Program.isPIE(bytes) {
      do throws(LoadFailure) {
        return try Program.load(bootfs, entry.path, shared: backing.code, me: Process.own, sched: sched, authority: authority,
                                stackPages: m.stackPages)
      } catch {
        throw LaunchError("can't load: \(error.message) (status \(error.status.rawValue))")
      }
    }
    do throws(Status) {
      return try Spawn.load(bootfs, entry.path, me: Process.own, sched: sched, authority: authority, stackPages: m.stackPages)
    } catch {
      throw LaunchError("can't load \(entry.path) (status \(error.rawValue))")
    }
  }

  /// `s` has no instance and none is coming. Its endpoint is still held here,
  /// so a call on it would wait for ever: the launcher answers each as a
  /// session that has ended (`stale`, which a mount tries once more and then
  /// reports).
  func down(_ s: Service) {
    guard let endpoint = s.place.endpoint, s.place.refusing == 0, !locked({ stopping }) else { return }
    let id = try? dispatcher.add(endpoint: endpoint.handle) { (got: consuming Received, m: inout Message) in
      if got.fromKernel { return }
      for h in tailHandles(m) { close(raw: h) }
      m.count = 0
      m.handleCount = 0
      try? Endpoint.reply(got.token, tag: 3, &m)  // IPCTag.noSession
    }
    s.place.refusing = id ?? 0
  }

  /// An instance of `s` is coming: the launcher takes no more of its calls,
  /// once the dispatcher has let go of its endpoint.
  func up(_ s: Service) {
    let id = s.place.refusing
    guard id != 0 else { return }
    s.place.refusing = 0
    dispatcher.unwatch(id)
    guard let done = try? Signal.create() else { return }
    let raw = done.raw
    dispatcher.after(1) {
      let h = Handle(raw: raw)
      try? Signal.raise(h, 1)
      _ = h.release()
    }
    _ = try? Signal.wait(done, mask: 1)
  }

  /// An instance of `s` has ended: what it was handed of the hardware comes back.
  func release(_ s: Service) {
    s.place.running.withLock { $0 = nil }
    backing.lock.lock()
    defer { backing.lock.unlock() }
    endGrant(s)
  }

  /// Under the backing's lock.
  func endGrant(_ s: Service) {
    guard let g = s.place.grant else { return }
    s.place.grant = nil
    if let devices = backing.devices, !devices.end(g) { note("\(s.manifest.service): its devices' lease did not clear") }
  }

  /// Whether `s` was given the root lease, and so the machine's devices with
  /// all the memory they use: its end frees that memory under them.
  func holdsRoot(_ s: Service) -> Bool { s.place.hadRoot }

  /// Restarts the machine now, telling nobody: firmware's reset, which stops
  /// the devices too. Returns only if that is refused, or there is no Trap for it.
  /// `devices`: what the one that holds the hardware has said of them.
  func resetMachine(_ why: String, devices: Devices = .mayRunOn) {
    note(why + ": resetting the machine, which stops its devices")
    if devices == .mayRunOn { note("a GPU's firmware may still be running after the reset: turn the power off before the next system starts") }
    guard let trapped = try? backing.trap(Traps.reset) else { return note("no trap to reset it with") }
    let r = sys(Call.lease, 13, trapped, 1)
    note("firmware refused the reset (status \(r.status))")
  }

  /// Ends every service, the last started first, and takes back its devices;
  /// but for the one that holds the hardware, where the machine is to go
  /// down with it (`sparingRoot`).
  func killAll(sparingRoot: Bool = false) {
    let all = locked { () -> [Service] in
      stopping = true
      return services.reversed()
    }
    for s in all where !(sparingRoot && holdsRoot(s)) {
      let made = locked { s.instance }
      made?.kill()
      if made != nil { release(s) }
    }
  }

  /// Who holds the hardware: the service given the root lease, and what this
  /// program kept.
  public var hardware: String {
    let all = locked { services }
    return backing.lock.withLock {
      var holders = ""
      for s in all where s.place.hadRoot { holders += (holders.utf8.isEmpty ? "" : ", ") + s.manifest.service }
      return "hardware: the root lease is \(holders.utf8.isEmpty ? "nobody" : holders)'s; "
        + "the launcher holds \(backing.traps?.count ?? 0) traps\(backing.devices?.hasRoot == true ? " and the root lease" : " and no lease")"
    }
  }

  /// What the programs loaded so far share: the objects whose code was made,
  /// how often it was mapped, and whether it is sealed; nil with none.
  public var shared: String? {
    backing.lock.withLock {
      let c = backing.code.counts
      if c.processes == 0 { return nil }
      return "shared: the code of \(c.objects) objects (\(c.codePages) pages) mapped \(c.mappings) times into \(c.processes) programs, "
        + "\(c.filePages) read-only pages from the image, \(c.framesSpared) frames spared; " + (backing.code.isSealed() ? "sealed" : "NOT SEALED")
    }
  }

  /// The control tree's files beside the shared ones: the crash records, the services' memory and the sampler.
  func controlNodes(_ tree: NodeTree) -> [TreeNode] {
    [tree.text("crash", read: { [self] in backing.crashes.text() }), tree.text("memory", read: { [self] in memory })] + traceNodes(tree)
  }

  /// Runs `body` once, `ns` from now, on the dispatcher's thread.
  func later(_ ns: Int64, _ body: @escaping @Sendable () -> Void) {
    dispatcher.after(UInt64(Clock.monotonic() + ns), body)
  }
}

extension Launcher {
  /// Whether `name` is a service that exports a tree.
  public func exports(_ name: String) -> Bool { service(name)?.manifest.exports == true }

  /// Whether any service's end is the launch's (`until`).
  public var marksUntil: Bool { locked { services.contains { $0.manifest.untilLine != 0 } } }
}

extension Launcher {
  /// Words every service's environment carries for its floor: none, so a
  /// service with no `LOG` has an empty one.
  static var floorWords: [String] { [] }
}
