// SPDX-License-Identifier: BSD-3-Clause

// The launcher's half over the frozen Croi Sys, for the host's tests
// (LaunchTests, DevMgrTests): a service in a job and a process, ends as a
// port's packets, and what `resource`, `programs` and the rest grant. The
// other half, over Athanor, is ../native: each declares the same names.

import IPC
import Node

/// A thread that can be waited for.
final class Worker: @unchecked Sendable {
  let thread: Handle

  @discardableResult
  init(_ body: @escaping @Sendable () -> Void) throws(Status) { thread = try Thread.spawn(body) }

  func join() { _ = try? thread.wait(for: Signals.terminated) }
  /// Waits until `deadline` at most.
  func join(deadline: Int64) { _ = try? thread.wait(for: Signals.terminated, deadline: deadline) }
}

/// A started program: its process.
final class Instance: @unchecked Sendable {
  /// The code of an instance `kill` ended.
  static let killedCode = Int64(CROI_TASK_RETCODE_SYSCALL_KILL)
  let process: Handle

  init(_ process: consuming Handle) { self.process = process }

  @discardableResult
  func kill() -> Bool { (try? Sys.kill(process)) != nil }

  /// Its return code, once it has ended.
  var returnCode: Int64? { (try? Process.info(process))?.returnCode }

  /// Waits until it has ended.
  func waitForEnd() throws(Status) { _ = try process.wait(for: Signals.terminated) }
}

/// The supervisor's queue: keys, posted or an instance's end.
final class EndQueue: @unchecked Sendable {
  let port: Handle

  init() throws(Status) { port = try Port.create() }

  func post(_ key: UInt64) { try? Port.queue(port, Packet(key: key)) }

  /// `key` is queued when `instance` ends.
  func watch(_ instance: Instance, _ key: UInt64) throws(Status) {
    try instance.process.bind(port: port, key: key, signals: Signals.terminated)
  }

  /// The next key; nil once `deadline` (nil: none) has passed.
  func next(deadline: Int64?) -> UInt64? { (try? Port.wait(port, deadline: deadline ?? infiniteDeadline))?.key }
}

/// What the kernel keeps for a service across its instances: its job.
final class Place: @unchecked Sendable {
  let job: Handle

  init(under parent: borrowing Handle, name: String) throws(Status) {
    job = try Job.create(parent: parent)
    // Named after its service (not every kernel can).
    try? job.setName(name)
  }
}

/// The channel to a running service's tree, used one caller at a time.
/// Once the service has answered, each call is bounded by `exportTimeout`
/// (a service that hangs later can't hang the launcher); the first, which
/// asks whether it is ready, waits for the reply or for the channel to
/// close, which its death does.
final class Export: @unchecked Sendable {
  let mutex = Lock()
  var client: NodeIPC.NodeClient
  /// `ready` has returned: set and read under the launcher's lock, so
  /// that a caller waiting for it doesn't wait on `mutex`, which `ready`
  /// holds for as long as the service takes.
  var answered = false

  init(_ channel: consuming Handle) {
    client = NodeIPC.NodeClient(channel: channel)
    client.connection.timeout = nil
  }

  /// Waits for the service to answer on its export: the first open of its
  /// root. Ends only with an answer or the channel's closing.
  func ready() -> Bool {
    mutex.lock()
    defer { mutex.unlock() }
    client.connection.timeout = nil
    guard (try? client.open("").takeChannel()) != nil else { return false }
    client.connection.timeout = Launcher.exportTimeout
    return true
  }

  /// The instance has ended: its channel has closed, which `ready` sees.
  func ended() {}
  var over: Bool { false }

  /// A new channel to the node `names` below the service's root.
  func open(_ names: [String]) throws(NodeIPC.NodeClient.Failure) -> Handle {
    mutex.lock()
    defer { mutex.unlock() }
    return try client.open(names.joined(separator: "/")).takeChannel()
  }
}

/// What the launcher starts services with and grants them: its job, and
/// the handles it was allowed.
final class Backing: @unchecked Sendable {
  /// The VMO the programs' entries borrow, held for as long as they are.
  let image: Handle?
  let job: Handle
  /// Why each reset of the machine was asked for (`resetMachine`).
  let resets = Locked<[String]>([])

  init(image: consuming Handle?, rootJob: borrowing Handle) throws(Status) {
    self.image = image
    job = try Job.create(parent: rootJob)
  }

  /// What `resource`, `programs` and `bootdata` grant (natively, from
  /// userboot), as raw handles the launcher owns: `allow` them before
  /// `start`.
  var grantableResources: [(kind: ResourceKind, handle: UInt32)] = []
  var grantableBootfs: UInt32 = 0
  var grantableBootData: UInt32 = 0
  /// The system resource's tracing range, which `tracing` grants (D102).
  var grantableTracing: UInt32 = 0
  /// Its INFO range, which `info` grants (D114).
  var grantableInfo: UInt32 = 0
  /// Its profile range, which `profile` grants.
  var grantableProfile: UInt32 = 0
  /// Its GPU priority range, which `gpupriority` grants (D198).
  var grantableGPUPriority: UInt32 = 0
  /// Its power, IOMMU and MSI ranges, which `power`, `iommu` and `msi` grant.
  var grantablePower: UInt32 = 0
  var grantableCPUControl: UInt32 = 0
  var grantableIOMMU: UInt32 = 0
  var grantableMSI: UInt32 = 0
  /// Its VMEX range, which `reload` grants (D122): only in images that
  /// push, the development ones.
  var grantableReload: UInt32 = 0
  /// The debuglog's ring and doorbell, which `debuglog` grants (D38).
  var grantableDebuglog: (ring: UInt32, counter: UInt32) = (0, 0)
  /// The UTC page (D48): every process is given it to read, a `clock`
  /// service writable.
  var utcPage: UInt32 = 0

  deinit {
    for r in grantableResources { close(raw: r.handle) }
    for raw in [
      grantableBootfs, grantableBootData, grantableTracing, grantableInfo, grantableProfile, grantableGPUPriority,
      grantablePower, grantableCPUControl, grantableIOMMU, grantableMSI, grantableReload,
    ] where raw != 0 { close(raw: raw) }
    if grantableDebuglog.ring != 0 { close(raw: [grantableDebuglog.ring, grantableDebuglog.counter]) }
    if utcPage != 0 { close(raw: utcPage) }
  }

}

/// A line of the launcher's own.
func note(_ text: String) { print("launcher: " + text) }

/// Bounds the calls of a client the launcher hands out.
func bound(_ client: inout NodeIPC.NodeClient) { client.connection.timeout = Launcher.exportTimeout }

extension Launcher {
  /// `image`, if given, is the VMO the programs' entries borrow (bootfs),
  /// held while the launcher lives, so a service restarts from it however
  /// long after.
  public convenience init(programs: [(name: String, entry: ProgramEntry)], image: consuming Handle? = nil,
                          rootJob: borrowing Handle) throws(Status) {
    try self.init(programs: programs, backing: try Backing(image: image, rootJob: rootJob))
  }

  /// A resource that manifests may grant with `resource KIND`.
  public func allow(resource kind: ResourceKind, _ handle: consuming Handle) {
    let raw = handle.release()
    locked { backing.grantableResources.append((kind, raw)) }
  }

  /// The bootfs that manifests may grant with `programs`.
  public func allow(bootfs: consuming Handle) {
    let raw = bootfs.release()
    locked { backing.grantableBootfs = raw }
  }

  /// The boot data that manifests may grant with `bootdata`.
  public func allow(bootData: consuming Handle) {
    let raw = bootData.release()
    locked { backing.grantableBootData = raw }
  }

  /// The system resource's tracing range, which manifests may grant with
  /// `tracing` (proc(4)'s /proc/trace).
  public func allow(tracing: consuming Handle) {
    let raw = tracing.release()
    locked { backing.grantableTracing = raw }
  }

  /// The system resource's INFO range, which manifests may grant with
  /// `info` (proc(4)'s /proc/cpu).
  public func allow(info: consuming Handle) {
    let raw = info.release()
    locked { backing.grantableInfo = raw }
  }

  /// The system resource's profile range, which manifests may grant with `profile`.
  public func allow(profile: consuming Handle) {
    let raw = profile.release()
    locked { backing.grantableProfile = raw }
  }

  /// The system resource's GPU priority range, which manifests may grant with `gpupriority` (D198).
  public func allow(gpuPriority: consuming Handle) {
    let raw = gpuPriority.release()
    locked { backing.grantableGPUPriority = raw }
  }

  /// The system resource's CPU range, which manifests may grant with `cpucontrol` (system(2)).
  public func allow(cpuControl: consuming Handle) {
    let raw = cpuControl.release()
    locked { backing.grantableCPUControl = raw }
  }

  /// The system resource's power, IOMMU and MSI ranges, which manifests may grant with `power`, `iommu` and `msi`.
  public func allow(power: consuming Handle) {
    let raw = power.release()
    locked { backing.grantablePower = raw }
  }

  public func allow(iommu: consuming Handle) {
    let raw = iommu.release()
    locked { backing.grantableIOMMU = raw }
  }

  public func allow(msi: consuming Handle) {
    let raw = msi.release()
    locked { backing.grantableMSI = raw }
  }

  /// The system resource's VMEX range, which manifests may grant with
  /// `reload` (hot reload, D122).
  public func allow(reload: consuming Handle) {
    let raw = reload.release()
    locked { backing.grantableReload = raw }
  }

  /// The debuglog's ring and its doorbell, which manifests may grant with
  /// `debuglog` (D38): reading it is holding them.
  public func allow(debuglog ring: consuming Handle, counter: consuming Handle) {
    let r = ring.release(), c = counter.release()
    locked { backing.grantableDebuglog = (r, c) }
  }

  /// The UTC page (D48), which every process is given to read and one whose
  /// manifest says `clock`, to write.
  public func allow(utcPage: consuming Handle) {
    let raw = utcPage.release()
    locked { backing.utcPage = raw }
  }

  /// The launcher's own threads beside its two: none here.
  func startBacking() {}

  /// A service's job: under its note group's (`notegroup`, started first), or the launcher's.
  func place(_ m: Manifest, index: Int) throws(Status) -> Place {
    if let group = locked({ services.first { !m.noteGroup.isEmpty && NodeIPC.same($0.manifest.service, m.noteGroup) } }) {
      return try Place(under: group.place.job, name: m.service)
    }
    return try Place(under: backing.job, name: m.service)
  }

  /// The number `about` gives `s`: its job's koid.
  func number(_ s: Service) -> UInt64? { try? s.place.job.info().koid }

  /// The export of an instance about to start, its serving end in `startup`.
  func export(_ s: Service, into startup: Startup) throws(Status) -> Export {
    let ends = try Channel.create()
    startup.add(ends.b, info: HandleType.info(HandleType.export))
    return Export(ends.a)
  }

  /// `g`, a mount of `target`, in `startup`: a channel of its own, and the
  /// forwarder it reconnects through.
  func mount(_ g: Manifest.Grant, of export: Export, through forwarder: consuming Handle,
             into startup: Startup) throws(NodeIPC.NodeClient.Failure) {
    if isLocked(export, g.subpath) {
      // A channel below it can't be opened yet: the forwarder waits for one.
      startup.mount(forwarder, at: g.path, g.placement, create: g.create)
      return
    }
    startup.mount(try export.open(g.subpath), at: g.path, g.placement, create: g.create, reconnect: forwarder)
  }

  /// `channel` at `path` in `startup`, reconnected through `forwarder`.
  func mount(_ channel: consuming Handle, at path: String, through forwarder: consuming Handle, into startup: Startup) {
    startup.mount(channel, at: path, reconnect: forwarder)
  }

  /// Starts `entry` for `s`: a process in its job, given what its manifest
  /// grants and what `startup` holds.
  func spawn(_ s: Service, _ entry: ProgramEntry, _ startup: Startup) throws(LaunchError) -> Instance {
    let m = s.manifest
    try granted(s, into: startup)
    extraStartup?(m.service, startup)
    let process: Handle
    do throws(Status) { process = try Process.create(job: s.place.job, name: m.service) } catch {
      throw LaunchError("process_create: \(error.rawValue)")
    }
    do throws(Status) { try Process.start(process, entry: entry, startup) } catch {
      // A program of the volume linked against other builds of bootfs's libraries than the
      // ones it holds now (linkmap(6)) is refused with ioDataIntegrity: it needs a rebuild (D202).
      throw LaunchError("process_start: \(error.rawValue)", kind: error == .ioDataIntegrity ? .rebuild : .other)
    }
    return Instance(process)
  }

  /// `s` has no instance and none is coming, or one is: its channel's
  /// closing says so to its clients here.
  func down(_ s: Service) {}
  func up(_ s: Service) {}
  /// An instance of `s` has ended.
  func release(_ s: Service) {}
  /// Ends every service: the launcher's job, and all under it.
  func killAll() { try? Sys.kill(backing.job) }

  /// Whether `s` is one that holds the hardware, and what would reset the
  /// machine for it: here, only kept for a test to see.
  func holdsRoot(_ s: Service) -> Bool { !s.manifest.resources.isEmpty }
  func resetMachine(_ why: String, devices: Devices = .mayRunOn) { backing.resets.withLock { $0.append(why) } }

  /// The control tree's files beside the shared ones.
  func controlNodes(_ tree: NodeTree) -> [TreeNode] { [tree.text("memory", read: { [self] in memory })] }
  /// The machine tree's, and the commands its `ctl` takes beside `reboot` and `poweroff`.
  func machineNodes(_ tree: NodeTree) -> [TreeNode] { [] }
  func machineCommand(_ words: [String]) -> (@Sendable () -> Void)? { nil }


  /// What each service holds of memory (TASK_STATS, in bytes) with what it
  /// started (its job's tree: devmgr's driver hosts, the plumber's
  /// programs), a line each, `NAME processes N private P shared S scaled
  /// X`, then the launcher's own as `launcher`. The services' resident
  /// memory is the sum of their private and scaled-shared bytes (V2's
  /// exit: services.rss), so a page they share, such as bootfs's, counts
  /// once among them. Where the stats can't be read (hosted), none.
  public var memory: String {
    // The stats of every process are read after the lock drops, on copies of
    // the jobs' handles: they take as long as the processes are many.
    var jobs: [(name: String, job: UInt32)] = []
    var own: [UInt64] = []
    locked {
      for s in services {
        // A service in another's note group is counted once, as itself.
        if !s.manifest.noteGroup.isEmpty, let koid = try? s.place.job.info().koid { own.append(koid) }
        if let copy = try? s.place.job.duplicate() { jobs.append((s.manifest.service, copy.release())) }
      }
    }
    var lines: [String] = []
    for j in jobs {
      let job = Handle(raw: j.job)
      let (processes, stats) = Self.memory(of: job, skipping: own)
      if processes > 0 { lines.append(Self.memoryLine(j.name, processes, stats)) }
    }
    if let me = try? Process.current(), let stats = try? Process.stats(me) {
      lines.append(Self.memoryLine("launcher", 1, stats))
    }
    return lines.joined()
  }

  /// The memory of `job`'s processes and of its child jobs' but those
  /// `skipping` names, summed; how many processes said.
  static func memory(of job: borrowing Handle, skipping: [UInt64] = []) -> (processes: Int, stats: TaskStats) {
    var sum = TaskStats(mapped: 0, privateBytes: 0, shared: 0, scaledShared: 0)
    var processes = 0
    func add(_ s: TaskStats) {
      sum.mapped += s.mapped
      sum.privateBytes += s.privateBytes
      sum.shared += s.shared
      sum.scaledShared += s.scaledShared
    }
    for koid in (try? Job.processes(job)) ?? [] {
      guard let p = try? job.child(koid), let s = try? Process.stats(p) else { continue }
      add(s)
      processes += 1
    }
    for koid in (try? Job.children(job)) ?? [] where !skipping.contains(koid) {
      guard let child = try? job.child(koid) else { continue }
      let (n, s) = memory(of: child, skipping: skipping)
      add(s)
      processes += n
    }
    return (processes, sum)
  }

  static func memoryLine(_ name: String, _ processes: Int, _ s: TaskStats) -> String {
    "\(name) processes \(processes) private \(s.privateBytes) shared \(s.shared) scaled \(s.scaledShared)\n"
  }
  /// Whether what `m` asks to be granted is there to grant.
  func checkGrantable(_ m: Manifest) throws(LaunchError) {
    for r in m.resources where !locked({ backing.grantableResources.contains { $0.kind == r.kind } }) {
      throw m.error(r.line, "no '\(r.kind.name)' resource to grant")
    }
    if m.programsLine != 0 && locked({ backing.grantableBootfs }) == 0 { throw m.error(m.programsLine, "no bootfs to grant") }
    if m.librariesLine != 0 && locked({ backing.grantableBootfs }) == 0 { throw m.error(m.librariesLine, "no bootfs to grant") }
    if m.bootfsLine != 0 && locked({ backing.grantableBootfs }) == 0 { throw m.error(m.bootfsLine, "no bootfs to grant") }
    if m.bootDataLine != 0 && locked({ backing.grantableBootData }) == 0 {
      throw m.error(m.bootDataLine, "no boot data to grant")
    }
    if m.debuglogLine != 0 && locked({ backing.grantableDebuglog.ring }) == 0 {
      throw m.error(m.debuglogLine, "no debuglog to grant")
    }
    if m.clockLine != 0 && locked({ backing.utcPage }) == 0 { throw m.error(m.clockLine, "no UTC page to grant") }
    if m.tracingLine != 0 && locked({ backing.grantableTracing }) == 0 {
      throw m.error(m.tracingLine, "no tracing resource to grant")
    }
    if m.infoLine != 0 && locked({ backing.grantableInfo }) == 0 { throw m.error(m.infoLine, "no info resource to grant") }
    if m.profileLine != 0 && locked({ backing.grantableProfile }) == 0 {
      throw m.error(m.profileLine, "no profile resource to grant")
    }
    if m.gpuPriorityLine != 0 && locked({ backing.grantableGPUPriority }) == 0 {
      throw m.error(m.gpuPriorityLine, "no GPU priority resource to grant")
    }
    if m.cpuControlLine != 0 && locked({ backing.grantableCPUControl }) == 0 {
      throw m.error(m.cpuControlLine, "no CPU resource to grant")
    }
    if m.powerLine != 0 && locked({ backing.grantablePower }) == 0 { throw m.error(m.powerLine, "no power resource to grant") }
    if m.iommuLine != 0 && locked({ backing.grantableIOMMU }) == 0 { throw m.error(m.iommuLine, "no IOMMU resource to grant") }
    if m.msiLine != 0 && locked({ backing.grantableMSI }) == 0 { throw m.error(m.msiLine, "no MSI resource to grant") }
    if m.reloadLine != 0 && locked({ backing.grantableReload }) == 0 {
      throw m.error(m.reloadLine, "no VMEX resource to grant (only images that push have one)")
    }
  }
  /// The handles `resource`, `bootdata`, `debuglog`, `programs`, `libraries` and
  /// `clock` grant an instance of `s`: duplicates of the launcher's, a new
  /// job under the service's, and the UTC page every process reads.
  func granted(_ s: Service, into startup: Startup) throws(LaunchError) {
    let m = s.manifest
    func duplicate(_ raw: UInt32, _ line: Int, _ rights: Rights = .sameRights) throws(LaunchError) -> UInt32 {
      let borrowed = Handle(raw: raw)  // the launcher still owns it
      let copy = try? borrowed.duplicate(rights).release()
      _ = borrowed.release()
      guard let copy else { throw m.error(line, "can't grant it") }
      return copy
    }
    for r in m.resources {
      let raw = locked { backing.grantableResources.first { $0.kind == r.kind }!.handle }
      startup.add(raw: try duplicate(raw, r.line), info: HandleType.info(HandleType.resource(r.kind)))
    }
    if m.debuglogLine != 0 {
      let d = locked { backing.grantableDebuglog }
      startup.add(raw: try duplicate(d.ring, m.debuglogLine), info: HandleType.info(HandleType.vmoDebuglog))
      startup.add(raw: try duplicate(d.counter, m.debuglogLine), info: HandleType.info(HandleType.debuglogCounter))
    }
    if m.bootDataLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableBootData }), m.bootDataLine),
                  info: HandleType.info(HandleType.vmoBootData))
    }
    // `programs`: bootfs and a job; `libraries`: bootfs, for dlopen's lib/;
    // `bootfs`: bootfs, to serve (once, whichever gave it).
    if m.programsLine != 0 || m.librariesLine != 0 || m.bootfsLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableBootfs }), max(m.programsLine, m.librariesLine, m.bootfsLine)),
                  info: HandleType.info(HandleType.vmoBootfs))
    }
    if m.programsLine != 0 {
      do throws(Status) {
        startup.add(try Job.create(parent: s.place.job), info: HandleType.info(HandleType.jobDefault))
      } catch {
        throw m.error(m.programsLine, "can't make a job: \(error.rawValue)")
      }
    }
    // `jobs`: the launcher's own job, every service's and what each starts
    // under it (proc's, D79), as argument 1 of PA_JOB_DEFAULT.
    if m.jobsLine != 0 {
      startup.add(raw: try duplicate(backing.job.raw, m.jobsLine), info: HandleType.info(HandleType.jobDefault, 1))
    }
    // `tracing`: the system resource's tracing range, as argument 1 of
    // PA_SYSTEM_RESOURCE (the whole range is argument 0).
    if m.tracingLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableTracing }), m.tracingLine),
                  info: HandleType.info(HandleType.resource(.system), 1))
    }
    // `info`: the INFO range, as argument 2.
    if m.infoLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableInfo }), m.infoLine),
                  info: HandleType.info(HandleType.resource(.system), 2))
    }
    // `profile`: the profile range, as argument 4; `gpupriority`: the GPU priority range, as argument 5 (D198).
    if m.profileLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableProfile }), m.profileLine),
                  info: HandleType.info(HandleType.resource(.system), 4))
    }
    if m.gpuPriorityLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableGPUPriority }), m.gpuPriorityLine),
                  info: HandleType.info(HandleType.resource(.system), 5))
    }
    // `cpucontrol`: the CPU range, as argument 9.
    if m.cpuControlLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableCPUControl }), m.cpuControlLine),
                  info: HandleType.info(HandleType.resource(.system), 9))
    }
    // `power`: the power range, as argument 6; `iommu`: the IOMMU range, 7; `msi`: the MSI range, 8.
    if m.powerLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantablePower }), m.powerLine),
                  info: HandleType.info(HandleType.resource(.system), 6))
    }
    if m.iommuLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableIOMMU }), m.iommuLine),
                  info: HandleType.info(HandleType.resource(.system), 7))
    }
    if m.msiLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableMSI }), m.msiLine),
                  info: HandleType.info(HandleType.resource(.system), 8))
    }
    // `reload`: the VMEX range, as argument 3.
    if m.reloadLine != 0 {
      startup.add(raw: try duplicate(locked({ backing.grantableReload }), m.reloadLine),
                  info: HandleType.info(HandleType.resource(.system), 3))
    }
    // The UTC page: to read, and with `clock`, to write.
    let utc = locked { backing.utcPage }
    if utc != 0 {
      startup.add(raw: try duplicate(utc, max(m.clockLine, m.serviceLine), [.read, .map, .transfer, .duplicate]),
                  info: HandleType.info(HandleType.vmoUTC, 0))
      if m.clockLine != 0 {
        startup.add(raw: try duplicate(utc, m.clockLine), info: HandleType.info(HandleType.vmoUTC, 1))
      }
    }
  }
}

/// What restarts and powers off the machine: devmgr's `dev/reboot`, the one
/// place that resets it (PSCI, ACPI's S5).
final class PowerSwitch {
  static let service = "devmgr"
  var client: NodeIPC.NodeClient

  static func present(_ launcher: Launcher) -> Bool { launcher.service(service) != nil }

  /// Refused with no devmgr to take the command.
  init(_ launcher: Launcher, _ command: String) throws(LaunchError) { client = try launcher.open(Self.service) }

  /// Returns only if the machine refused.
  func fire(_ command: String) throws(LaunchError) {
    do throws(NodeIPC.NodeClient.Failure) { try client.writeText(command + "\n", "dev/reboot") } catch {
      throw LaunchError("\(Self.service) refused \(command)")
    }
  }
}

/// Runs `body` once, `ns` from now, on a thread of its own.
func later(_ ns: Int64, _ body: @escaping @Sendable () -> Void) {
  _ = try? Worker {
    sleep(until: Clock.monotonic() + ns)
    body()
  }
}

extension Launcher {
  /// Words every service's environment carries for its floor: a debug
  /// build's log lines wait for the console (Log).
  static var floorWords: [String] { ["log.pace=on"] }

  /// None: /proc is a service of its own to the host's tests.
  static let ownTrees: [String] = []
  func ownTree(_ name: String) throws(Status) -> Handle { throw .notFound }
}
