// SPDX-License-Identifier: BSD-3-Clause

// The launcher (architecture §3): reads manifests, makes a job and a
// process per service, builds each process's namespace from what its
// manifest grants and nothing else, passes handles in, and restarts
// services by their manifests' policies.
//
// A process's start is its Startup (D65): its namespace as PA_NS_DIR
// handles named in the names table, its export's server end, the board,
// and what `resource`, `programs` and `bootdata` grant. An exporting
// service is ready when it answers on its export.
//
// A process's /svc is a tree the launcher serves for it, holding only the
// services it was granted. Each name there forwards to the service's
// current instance, so after a restart a client reconnects by opening the
// path again. Restarts happen on a supervisor thread, never the
// dispatcher's: a restart waits on the restarting service, which needs the
// dispatcher to answer for its /svc.

import Directives
import IPC
import Node

/// Where the apps installed on a volume are (D188). The launcher reads
/// each app's manifest and its program through these, as the one that
/// holds the right to make memory run, so what runs is what the launcher
/// made runnable of a file it was allowed to run, never a file some other
/// service made runnable.
public struct AppSource: Sendable {
  /// App `app`'s manifest text.
  public var manifest: @Sendable (_ app: String) throws(LaunchError) -> String
  /// App `app`'s program `program`, as memory the launcher made runnable:
  /// refused unless the file is allowed to run.
  public var program: @Sendable (_ app: String, _ program: String) throws(LaunchError) -> ProgramEntry
  /// Whether the program is there and allowed to run, without making it
  /// runnable: what `install` asks, so that the installer hears it refused
  /// rather than the first start failing.
  public var allowed: @Sendable (_ app: String, _ program: String) throws(LaunchError) -> Void
  /// A new channel to the tree of app `app`'s hot directory `directory`: its
  /// files, made runnable by the launcher for the app's hot reload (D195).
  /// nil if the image has none.
  public var hot: (@Sendable (_ app: String, _ directory: String) throws(LaunchError) -> Handle)?
  /// The services app `app` may `use` and `mount`: its install record
  /// (D188), none if it has none.
  public var grants: @Sendable (_ app: String) throws(LaunchError) -> [String]

  public init(manifest: @escaping @Sendable (String) throws(LaunchError) -> String,
              program: @escaping @Sendable (String, String) throws(LaunchError) -> ProgramEntry,
              allowed: @escaping @Sendable (String, String) throws(LaunchError) -> Void,
              hot: (@Sendable (String, String) throws(LaunchError) -> Handle)? = nil,
              grants: @escaping @Sendable (String) throws(LaunchError) -> [String] = { _ in [] }) {
    self.hot = hot
    self.grants = grants
    self.manifest = manifest
    self.program = program
    self.allowed = allowed
  }
}

public final class Launcher: @unchecked Sendable {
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
    func ready() throws(NodeIPC.NodeClient.Failure) {
      mutex.lock()
      defer { mutex.unlock() }
      client.connection.timeout = nil
      _ = try client.open("").takeChannel()
      client.connection.timeout = Launcher.exportTimeout
    }

    /// A new channel to the node `names` below the service's root.
    func open(_ names: [String]) throws(NodeIPC.NodeClient.Failure) -> Handle {
      mutex.lock()
      defer { mutex.unlock() }
      return try client.open(names.joined(separator: "/")).takeChannel()
    }
  }

  /// How the wait for one instance's answer ended, for the launch that started it.
  final class Readiness: @unchecked Sendable {
    let lock = Lock()
    var error: LaunchError?
  }

  /// A service and its current instance.
  final class Service: @unchecked Sendable {
    /// Replaced only for an app on the volume that is installed again.
    var manifest: Manifest
    let index: Int
    /// An app installed from the volume (D188): its program is read from
    /// there at each start, and a `remove` takes it out of the lists.
    var volume = false
    var removed = false
    /// The words after `start SERVICE` that started the current instance,
    /// given to it after its manifest's `arg` lines, and to a restart.
    var startArgs: [String] = []
    var job: Handle
    var process: Handle?
    var export: Export?
    /// Its /svc tree, if it uses any service.
    var svc: NodeTree?
    /// The /svc trees of the services that use it, and its name there, to
    /// remount after a restart; for a per-client service, the client and
    /// its grants, to open its tree again.
    var usedBy: [(svc: NodeTree, name: String, client: String, grants: [String])] = []
    /// Its mounts' forwarders, made at its first start: a node for each
    /// `mount` of a service, which its namespace reconnects through
    /// (PA_NS_RECONNECT) when that service restarts.
    var forwarders: NodeTree?
    /// The forwarders of the mounts of it, and the directory each opens,
    /// to point at the new instance after a restart.
    var mountedBy: [(tree: NodeTree, name: String, subpath: [String])] = []
    /// Its instance runs a pushed build.
    var pushed = false
    /// `restart` was asked for: the next end restarts it, whatever its
    /// policy, and isn't counted against it.
    var restartAsked = false
    /// `end` was asked for, and nothing has asked for it to start again:
    /// no end of it is restarted, whatever its policy, and an instance being
    /// made is ended as it starts.
    var endAsked = false
    /// `start` was asked for (an app, D114): the supervisor starts it.
    var startAsked = false
    /// The supervisor took that `start` and is launching: cleared with the
    /// state the launch ends in, in the same lock, so a client that sees
    /// `failed` or `running` and starts again is not ignored as a start
    /// still in progress.
    var starting = false
    /// Its current instance exports and has not answered yet: a launch
    /// waits for it, and says how it went if the instance ends meanwhile.
    var awaitingReady = false
    var state = "not started"
    var instances = 0
    var restarts: [Int64] = []

    /// The current instance's return code, once it has ended.
    func returnCode() -> Int64? {
      guard let raw = process?.raw else { return nil }
      let p = Handle(raw: raw)  // borrowed: `process` still owns it
      let info = try? Process.info(p)
      _ = p.release()
      return info?.returnCode
    }

    init(_ manifest: Manifest, index: Int, job: consuming Handle) {
      self.manifest = manifest
      self.index = index
      self.job = job
    }
  }

  /// A restart storm ends here: this many in `restartWindow`, and the
  /// service is left down.
  public static let maxRestarts = 5
  /// The state of an app of the volume that the loader refused for the libraries it was linked
  /// against (D202): the status line says it, and `apps` marks it `rebuild`.
  public static let rebuildState = "rebuild needed: libraries changed"
  public static let restartWindow: Int64 = 30_000_000_000
  /// How long a call to a service that has answered waits for its reply.
  public static let exportTimeout: Int64 = 5_000_000_000
  /// How long a service starts before the log says it is still waited for.
  public static let stillWaiting: Int64 = 5_000_000_000

  /// What a manifest's `program` may name (no hashed collections in tier 0).
  let programs: [(name: String, entry: ProgramEntry)]
  /// The VMO the programs' entries borrow, held for as long as they are.
  let image: Handle?
  /// A pushed build of a program, looked for before bootfs's (push and
  /// run: the launcher's own `/dev/bin`, in a cpu image). Called on the
  /// thread that starts the service, never the dispatcher's.
  public var pushed: (@Sendable (String) -> ProgramEntry?)?
  /// Called with a service's name once it has answered on its export.
  public var readied: (@Sendable (String) -> Void)?
  /// Where apps installed on the volume are (D188): their manifests and
  /// programs, read from the volume. Nil where an image has no volume to
  /// install from, which refuses `install`.
  public var volume: AppSource?
  /// Where the lines that are detail go: the ends `stop`'s kill makes.
  public var detail: ((String) -> Void)?
  /// The values of the command line's `croi.log=` words (D209): each program
  /// started gets its level in `LOG`.
  public var logSpecs: [String] = []
  /// A line for the log: a service that exited, and what was done.
  public var log: (@Sendable (String) -> Void)?
  let dispatcher: IPCDispatcher
  let job: Handle
  let supervisor: Handle
  /// The session's /srv.
  public let board: SrvBoard
  /// The launcher's own tree: `status`.
  public let tree: NodeTree
  /// The environment groups (D81): each service's /env, and /svc/env.
  public let env: EnvGroups
  /// The boot's id, `BOOT` in every service's /env: what is only for this
  /// boot is marked with it (a setting in use, settings(2)). Drawn anew by
  /// each launcher; devmgr's is given the one it was started with. Set
  /// before `start`.
  public var boot: String
  var statusNode: TreeNode?
  /// What `launcher` grants: `status`, and `ctl` (`kill` and `restart SERVICE`), on a
  /// dispatcher and thread of its own, made when first granted (a /svc
  /// tree forwards walks to it from the launcher's dispatcher, which can't
  /// wait on itself).
  var control: (dispatcher: IPCDispatcher, tree: NodeTree, nodes: [TreeNode], thread: UInt32)?
  /// What `machine` grants (Machine.swift), made the same way.
  var machine: (dispatcher: IPCDispatcher, tree: NodeTree, nodes: [TreeNode], thread: UInt32)?
  /// A restart or power-off has been asked: once.
  var machineAsked = false
  let mutex = Lock()
  /// One install at a time: the check that a name is free and its service.
  let installing = Lock()
  var services: [Service] = []
  /// Services whose restart failed, perhaps for a service they use that was
  /// down too (cpu, whose net ended with it, its end seen first): each
  /// tried again whenever another starts, until it does.
  var waiting: [Service] = []
  var stopping = false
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
  /// What an instance of the named service is given beyond its manifest's
  /// grants, added to its Startup afresh for each instance: devmgr's for a
  /// driver host, its device's handles and the mounts its class needs
  /// (a keyboard's /dev/kbin, D83). Set before `start`.
  public var extraStartup: ((String, Startup) -> Void)?
  /// The launcher's two threads (raw handles; 0 if not started).
  var dispatcherThread: UInt32 = 0
  var supervisorThread: UInt32 = 0
  var running = false

  /// `image`, if given, is the VMO the programs' entries borrow (bootfs),
  /// held while the launcher lives, so a service restarts from it however
  /// long after.
  public init(programs: [(name: String, entry: ProgramEntry)], image: consuming Handle? = nil,
              rootJob: borrowing Handle) throws(Status) {
    self.programs = programs
    self.image = image
    dispatcher = try IPCDispatcher()
    job = try Job.create(parent: rootJob)
    supervisor = try Port.create()
    board = SrvBoard(dispatcher: dispatcher)
    env = try EnvGroups()
    boot = Self.bootID(try CPRNG.draw(count: 8))
    tree = NodeTree(dispatcher: dispatcher)
    // A strong capture (Embedded Swift has no unowned): stop() removes the
    // leaf, which ends the cycle.
    statusNode = tree.text("status", read: { [self] in status })
  }

  deinit {
    for r in grantableResources { close(raw: r.handle) }
    for raw in [
      grantableBootfs, grantableBootData, grantableTracing, grantableInfo, grantableProfile, grantableGPUPriority,
      grantablePower, grantableCPUControl, grantableIOMMU, grantableMSI, grantableReload,
    ] where raw != 0 { close(raw: raw) }
    if grantableDebuglog.ring != 0 { close(raw: [grantableDebuglog.ring, grantableDebuglog.counter]) }
    if utcPage != 0 { close(raw: utcPage) }
  }

  /// Bytes as hexadecimal digits.
  static func bootID(_ bytes: [UInt8]) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for b in bytes {
      out.append(digits[Int(b >> 4)])
      out.append(digits[Int(b & 15)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// A resource that manifests may grant with `resource KIND`.
  public func allow(resource kind: ResourceKind, _ handle: consuming Handle) {
    let raw = handle.release()
    locked { grantableResources.append((kind, raw)) }
  }

  /// The bootfs that manifests may grant with `programs`.
  public func allow(bootfs: consuming Handle) {
    let raw = bootfs.release()
    locked { grantableBootfs = raw }
  }

  /// The boot data that manifests may grant with `bootdata`.
  public func allow(bootData: consuming Handle) {
    let raw = bootData.release()
    locked { grantableBootData = raw }
  }

  /// The system resource's tracing range, which manifests may grant with
  /// `tracing` (proc(4)'s /proc/trace).
  public func allow(tracing: consuming Handle) {
    let raw = tracing.release()
    locked { grantableTracing = raw }
  }

  /// The system resource's INFO range, which manifests may grant with
  /// `info` (proc(4)'s /proc/cpu).
  public func allow(info: consuming Handle) {
    let raw = info.release()
    locked { grantableInfo = raw }
  }

  /// The system resource's profile range, which manifests may grant with `profile`.
  public func allow(profile: consuming Handle) {
    let raw = profile.release()
    locked { grantableProfile = raw }
  }

  /// The system resource's GPU priority range, which manifests may grant with `gpupriority` (D198).
  public func allow(gpuPriority: consuming Handle) {
    let raw = gpuPriority.release()
    locked { grantableGPUPriority = raw }
  }

  /// The system resource's CPU range, which manifests may grant with `cpucontrol` (system(2)).
  public func allow(cpuControl: consuming Handle) {
    let raw = cpuControl.release()
    locked { grantableCPUControl = raw }
  }

  /// The system resource's power, IOMMU and MSI ranges, which manifests may grant with `power`, `iommu` and `msi`.
  public func allow(power: consuming Handle) {
    let raw = power.release()
    locked { grantablePower = raw }
  }

  public func allow(iommu: consuming Handle) {
    let raw = iommu.release()
    locked { grantableIOMMU = raw }
  }

  public func allow(msi: consuming Handle) {
    let raw = msi.release()
    locked { grantableMSI = raw }
  }

  /// The system resource's VMEX range, which manifests may grant with
  /// `reload` (hot reload, D122).
  public func allow(reload: consuming Handle) {
    let raw = reload.release()
    locked { grantableReload = raw }
  }

  /// The debuglog's ring and its doorbell, which manifests may grant with
  /// `debuglog` (D38): reading it is holding them.
  public func allow(debuglog ring: consuming Handle, counter: consuming Handle) {
    let r = ring.release(), c = counter.release()
    locked { grantableDebuglog = (r, c) }
  }

  /// The UTC page (D48), which every process is given to read and one whose
  /// manifest says `clock`, to write.
  public func allow(utcPage: consuming Handle) {
    let raw = utcPage.release()
    locked { self.utcPage = raw }
  }

  func locked<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
    mutex.lock()
    defer { mutex.unlock() }
    return try body()
  }

  /// One line a service: its name, state and restart count.
  public var status: String {
    locked {
      services.filter { !$0.removed }.map {
        "\($0.manifest.service) \($0.state) restarts \($0.instances > 0 ? $0.instances - 1 : 0)\($0.pushed ? " pushed" : "")\($0.volume ? " volume" : "")\n"
      }
        .joined()
    }
  }

  /// One line an app (D114): its service, its name, whether it runs, and
  /// its kind (`SERVICE<TAB>NAME<TAB>running|stopped|rebuild<TAB>app|preferences|test`;
  /// `rebuild` when the loader refused it for the libraries it was linked
  /// against, D202), and, if its manifest has an `icon`, an empty field and
  /// the icon file's path: `/lib/icons/NAME` for bootfs's service,
  /// `/data/apps/SERVICE/NAME` for an app on the volume. A service with an
  /// icon and no `app` has a line too, of the kind `service`, named by its
  /// service: Deskbar draws its icon for the windows that are its own
  /// (Tracker's, terminal's), and leaves it out of its menus.
  public var apps: String {
    locked {
      services.compactMap { s -> String? in
        let m = s.manifest
        guard !s.removed, m.app != nil || !m.icon.isEmpty else { return nil }
        let kind = m.app == nil ? "service" : m.preferences ? "preferences" : m.test ? "test" : "app"
        let state = s.process != nil ? "running" : NodeIPC.same(s.state, Self.rebuildState) ? "rebuild" : "stopped"
        var line = "\(m.service)\t\(m.app ?? m.service)\t\(state)\t\(kind)"
        if !m.icon.isEmpty { line += "\t\t" + (s.volume ? "/data/apps/\(m.service)/" : "/lib/icons/") + m.icon }
        return line + "\n"
      }
      .joined()
    }
  }

  /// What each service is, a line each, its fields separated by tabs: its job's koid, its group (`apps` for an app, else
  /// the manifest's `group`, `desktop` or `system`), its name, its `describe` sentence and the services it uses, spaced (D218). A process belongs to the
  /// deepest of these jobs above it, which Inspector finds by proc(4)'s `jobs`.
  public var about: String {
    locked { services.compactMap { s -> String? in
      guard let koid = try? s.job.info().koid else { return nil }
      return Self.aboutLine(koid, s.manifest)
    } }.joined()
  }

  /// One service's line of `about`. A static function with no closure over a `var`: a short String built in one came out corrupt on arm64.
  static func aboutLine(_ koid: UInt64, _ m: Manifest) -> String {
    var group = "system"
    if m.app != nil {
      group = "apps"
    } else if !m.group.isEmpty {
      group = m.group
    }
    var uses = ""
    var seen: [String] = []
    for g in m.grants {
      var again = false
      for s in seen where NodeIPC.same(s, g.service) { again = true }
      if again { continue }
      seen.append(g.service)
      if !uses.isEmpty { uses += " " }
      uses += g.service
    }
    return "\(koid)\t\(group)\t\(m.service)\t\(m.describe)\t\(uses)\n"
  }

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
        if !s.manifest.noteGroup.isEmpty, let koid = try? s.job.info().koid { own.append(koid) }
        if let copy = try? s.job.duplicate() { jobs.append((s.manifest.service, copy.release())) }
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
  // MARK: Starting

  /// Reads the manifests and starts every service, each after those it
  /// uses are ready. Any error stops the launch, with its file and line.
  public func start(_ files: [(path: String, text: String)]) throws(LaunchError) {
    var manifests: [Manifest] = []
    for f in files { manifests.append(try Manifest(file: f.path, text: f.text)) }
    let order = try launchOrder(manifests, programs: programs.map { $0.name })
    for m in manifests { try checkGrantable(m) }
    startThreads()
    // Started one after another, each as soon as it has begun, and waited for
    // on a thread of its own: only what uses a service, and at the end the
    // launch, wait for it.
    var pending: [(name: String, thread: UInt32, outcome: Readiness)] = []
    func finish(_ p: (name: String, thread: UInt32, outcome: Readiness)) throws(LaunchError) {
      if p.thread != 0 { try? Thread.join(Handle(raw: p.thread)) }
      if let error = p.outcome.lock.withLock({ p.outcome.error }) { throw error }
    }
    func awaiting(_ name: String) throws(LaunchError) {
      while let i = pending.firstIndex(where: { NodeIPC.same($0.name, name) }) {
        try finish(pending.remove(at: i))
      }
    }
    for m in order {
      for g in m.grants where !NodeIPC.same(g.service, "env") { try awaiting(g.service) }
      let service = try add(m)
      // An app waits to be asked for.
      if m.app != nil {
        locked { service.state = "stopped" }
        continue
      }
      let begun = try begin(service)
      let outcome = Readiness()
      let thread = waiter(service, begun) { error in outcome.lock.withLock { outcome.error = error } }
      pending.append((m.service, thread, outcome))
    }
    while let p = pending.first {
      pending.removeFirst()
      try finish(p)
    }
  }

  /// Starts the one service `file` describes and returns once its process
  /// runs, without waiting for its answer: `answered` is called, on a thread
  /// of its own, with nil when it has answered, or with why it can't. There
  /// is no time limit. It isn't an app, and what it uses must have answered.
  public func startUnawaited(_ file: (path: String, text: String),
                             answered: @escaping @Sendable (LaunchError?) -> Void) throws(LaunchError) {
    let m = try Manifest(file: file.path, text: file.text)
    try checkGrantable(m)
    startThreads()
    let service = try add(m)
    let thread = waiter(service, try begin(service), answered)
    if thread != 0 { _ = Handle(raw: thread) }  // closed, not waited for
  }

  /// Waits for an instance that has begun on a thread of its own, which
  /// hands how that went to `done`: the thread's handle, or 0 where there
  /// is none and it has been waited for here.
  private func waiter(_ service: Service, _ begun: (instance: Int, export: Export?),
                      _ done: @escaping @Sendable (LaunchError?) -> Void) -> UInt32 {
    let wait: @Sendable () -> Void = { [self] in
      var failure: LaunchError?
      do throws(LaunchError) { try awaitReady(service, instance: begun.instance, export: begun.export) } catch {
        failure = error
      }
      done(failure)
    }
    if let thread = try? Thread.spawn(wait) { return thread.release() }
    wait()
    return 0
  }

  /// A service made from `m`, with its job and its /svc; not yet started.
  private func add(_ m: Manifest) throws(LaunchError) -> Service {
    let service: Service
    do throws(Status) {
      // Under its note group's job (`notegroup`, started first), or the
      // launcher's.
      let group = locked { services.first { !m.noteGroup.isEmpty && NodeIPC.same($0.manifest.service, m.noteGroup) } }
      let made = if let group { try Job.create(parent: group.job) } else { try Job.create(parent: job) }
      mutex.lock()
      service = Service(m, index: services.count, job: made)
      services.append(service)
      mutex.unlock()
      // Named after its service (not every kernel can).
      try? service.job.setName(m.service)
    } catch {
      throw LaunchError("\(m.file): can't make a job: \(error.rawValue)")
    }
    if m.grants.contains(where: { $0.viaSvc }) || m.launcherLine != 0 || m.machineLine != 0 || m.hotLine != 0 { try buildSvc(service) }
    return service
  }

  /// Whether what `m` asks to be granted is there to grant.
  private func checkGrantable(_ m: Manifest) throws(LaunchError) {
    for r in m.resources where !locked({ grantableResources.contains { $0.kind == r.kind } }) {
      throw m.error(r.line, "no '\(r.kind.name)' resource to grant")
    }
    if m.programsLine != 0 && locked({ grantableBootfs }) == 0 { throw m.error(m.programsLine, "no bootfs to grant") }
    if m.librariesLine != 0 && locked({ grantableBootfs }) == 0 { throw m.error(m.librariesLine, "no bootfs to grant") }
    if m.bootfsLine != 0 && locked({ grantableBootfs }) == 0 { throw m.error(m.bootfsLine, "no bootfs to grant") }
    if m.bootDataLine != 0 && locked({ grantableBootData }) == 0 {
      throw m.error(m.bootDataLine, "no boot data to grant")
    }
    if m.debuglogLine != 0 && locked({ grantableDebuglog.ring }) == 0 {
      throw m.error(m.debuglogLine, "no debuglog to grant")
    }
    if m.clockLine != 0 && locked({ utcPage }) == 0 { throw m.error(m.clockLine, "no UTC page to grant") }
    if m.tracingLine != 0 && locked({ grantableTracing }) == 0 {
      throw m.error(m.tracingLine, "no tracing resource to grant")
    }
    if m.infoLine != 0 && locked({ grantableInfo }) == 0 { throw m.error(m.infoLine, "no info resource to grant") }
    if m.profileLine != 0 && locked({ grantableProfile }) == 0 {
      throw m.error(m.profileLine, "no profile resource to grant")
    }
    if m.gpuPriorityLine != 0 && locked({ grantableGPUPriority }) == 0 {
      throw m.error(m.gpuPriorityLine, "no GPU priority resource to grant")
    }
    if m.cpuControlLine != 0 && locked({ grantableCPUControl }) == 0 {
      throw m.error(m.cpuControlLine, "no CPU resource to grant")
    }
    if m.powerLine != 0 && locked({ grantablePower }) == 0 { throw m.error(m.powerLine, "no power resource to grant") }
    if m.iommuLine != 0 && locked({ grantableIOMMU }) == 0 { throw m.error(m.iommuLine, "no IOMMU resource to grant") }
    if m.msiLine != 0 && locked({ grantableMSI }) == 0 { throw m.error(m.msiLine, "no MSI resource to grant") }
    if m.reloadLine != 0 && locked({ grantableReload }) == 0 {
      throw m.error(m.reloadLine, "no VMEX resource to grant (only images that push have one)")
    }
  }

  /// `service`'s state as `status` says it (`running`, `starting`,
  /// `failed`, `exited N`), or nil for one there isn't.
  public func state(of service: String) -> String? {
    guard let s = self.service(service) else { return nil }
    return locked { s.state }
  }

  func startThreads() {
    guard !running else { return }
    running = true
    try? env.start()
    dispatcherThread = (try? Thread.spawn { [self] in try? dispatcher.run() })?.release() ?? 0
    supervisorThread = (try? Thread.spawn { [self] in supervise() })?.release() ?? 0
  }

  /// The service a manifest names.
  func service(_ name: String) -> Service? { locked { services.first { NodeIPC.same($0.manifest.service, name) } } }

  /// A per-client service's tree for `client`: its `clients` node serves
  /// it on a new channel, given `client`'s grants. nil if refused.
  static func clientTree(_ export: Export, client: String, grants: [String]) -> Handle? {
    guard let ch = try? export.open(["clients"]), let ends = try? Channel.create() else { return nil }
    var clients = LaunchIPC.ClientsClient(channel: ch)
    guard (try? clients.open(client: client, grants: grants, node: ends.b)) != nil else { return nil }
    return ends.a
  }

  /// A service's /svc tree: a forwarding node for each service it uses.
  func buildSvc(_ s: Service) throws(LaunchError) {
    let svc = NodeTree(dispatcher: dispatcher)
    for g in s.manifest.grants where g.viaSvc && !NodeIPC.same(g.service, "env") {
      guard let target = service(g.service), let export = locked({ target.export }) else {
        if g.optional {
          print("launcher: \(s.manifest.service): /svc/\(g.name) left out, no service '\(g.service)' running")
          continue
        }
        throw s.manifest.error(g.line, "service '\(g.service)' isn't running")
      }
      let grants = s.manifest.grantLines.filter { NodeIPC.same($0.service, g.service) }.map { $0.words }
      if target.manifest.perClient {
        guard let tree = Self.clientTree(export, client: s.manifest.service, grants: grants) else {
          if g.optional {
            print("launcher: \(s.manifest.service): /svc/\(g.name) left out, '\(g.service)' refused its tree")
            continue
          }
          throw s.manifest.error(g.line, "service '\(g.service)' refused this service's tree")
        }
        svc.mount(g.name, tree, removeWhenGone: false)
      } else {
        do throws(NodeIPC.NodeClient.Failure) {
          svc.mount(g.name, try export.open([]), removeWhenGone: false)
        } catch {
          throw s.manifest.error(g.line, "service '\(g.service)' doesn't answer")
        }
      }
      locked { target.usedBy.append((svc, g.name, s.manifest.service, grants)) }
    }
    // `use env`: the launcher's own (its `new`), not a service.
    for g in s.manifest.grants where g.viaSvc && NodeIPC.same(g.service, "env") {
      do throws(Status) {
        let ends = try Channel.create()
        try env.tree.serve(ends.b)
        svc.mount(g.name, ends.a, removeWhenGone: false)
      } catch {
        throw s.manifest.error(g.line, "can't serve /svc/\(g.name): \(error.rawValue)")
      }
    }
    if s.manifest.launcherLine != 0 {
      do throws(Status) {
        svc.mount("launcher", try controlChannel(), removeWhenGone: false)
      } catch {
        throw s.manifest.error(s.manifest.launcherLine, "can't serve the launcher's tree: \(error.rawValue)")
      }
    }
    if s.manifest.machineLine != 0 {
      do throws(Status) {
        svc.mount("machine", try machineChannel(), removeWhenGone: false)
      } catch {
        throw s.manifest.error(s.manifest.machineLine, "can't serve the machine's tree: \(error.rawValue)")
      }
    }
    // `hot`: an app on the volume's own images, made runnable here (D195).
    if s.manifest.hotLine != 0 {
      guard s.volume, let hot = volume?.hot else {
        throw s.manifest.error(s.manifest.hotLine, "'hot' is for an app on the volume of an image that runs apps from it")
      }
      do throws(LaunchError) {
        svc.mount("hot", try hot(s.manifest.service, s.manifest.hotDirectory), removeWhenGone: false)
      } catch {
        throw s.manifest.error(s.manifest.hotLine, "can't serve /svc/hot: \(error.description)")
      }
    }
    locked { s.svc = svc }
  }

  /// Starts an instance of `s`, and waits for it to answer on its export if
  /// it exports.
  func launch(_ s: Service) throws(LaunchError) {
    let begun = try begin(s)
    try awaitReady(s, instance: begun.instance, export: begun.export)
  }

  /// Starts an instance of `s`: its process, running; `awaitReady` is what
  /// says it is ready.
  func begin(_ s: Service) throws(LaunchError) -> (instance: Int, export: Export?) {
    locked { s.starting = true }
    do throws(LaunchError) { return try beginClaimed(s) } catch {
      locked { s.starting = false }
      throw error
    }
  }

  func beginClaimed(_ s: Service) throws(LaunchError) -> (instance: Int, export: Export?) {
    let m = s.manifest
    let failed = { (what: String) -> LaunchError in
      self.locked { s.state = "failed"; s.starting = false }
      return LaunchError("\(m.file):\(m.serviceLine): can't start '\(m.service)': \(what)")
    }
    func sys<R: ~Copyable>(_ what: String, _ body: () throws(Status) -> R) throws(LaunchError) -> R {
      do throws(Status) { return try body() } catch { throw failed("\(what): \(error.rawValue)") }
    }
    // Its name first, as argv[0].
    // Its environment is its /env (D81), made from its manifest's `env`
    // lines; the Startup carries only the logging words (D209), below.
    let asked = locked { s.startArgs }
    let startup = Startup(args: [m.service] + m.args + asked)
    if let level = LogSpec.level(in: logSpecs, for: m.service, program: m.program) {
      startup.environment = ["LOG=" + level]
    }
    startup.environment.append("log.pace=on")
    // One that may run a launcher of its own (`programs`: devmgr) gets the
    // list too, for what it starts.
    if m.programsLine != 0 { startup.environment += logSpecs.map { LogSpec.word + $0 } }
    // An app on the volume builds its /svc when it first starts: the
    // services it uses may not have been there when it was installed.
    if s.volume, locked({ s.svc }) == nil, m.grants.contains(where: { $0.viaSvc }) || m.hotLine != 0 { try buildSvc(s) }
    var variables = EnvGroups.variables(m.environment)
    variables.removeAll { $0.name.utf8.elementsEqual("BOOT".utf8) }
    variables.append((name: "BOOT", elements: [boot]))
    startup.mount(try sys("its /env") { () throws(Status) in try env.channel(variables) }, at: "/env")
    var export: Export?
    if m.exports {
      let ends = try sys("its export") { () throws(Status) in try Channel.create() }
      startup.add(ends.b, info: HandleType.info(HandleType.export))
      export = Export(ends.a)
    }
    try mounts(for: s, into: startup)
    try granted(s, into: startup)
    extraStartup?(m.service, startup)
    // An installed app's program first, from the volume; else a pushed
    // build, then bootfs's.
    let entry: ProgramEntry
    var fromPush = false
    if s.volume {
      guard let volume else { throw failed("no volume to start it from") }
      do throws(LaunchError) { entry = try volume.program(m.service, m.program) } catch {
        throw failed(error.description)
      }
    } else if let p = pushed?(m.program) {
      entry = p
      fromPush = true
    } else if let program = programs.first(where: { NodeIPC.same($0.name, m.program) }) {
      entry = program.entry
    } else {
      throw failed("no program '\(m.program)'")
    }
    locked { s.pushed = fromPush }
    let process = try sys("process_create") { () throws(Status) in try Process.create(job: s.job, name: m.service) }
    do throws(Status) {
      try Process.start(process, entry: entry, startup)
    } catch {
      // A program of the volume linked against other builds of bootfs's libraries than the
      // ones it holds now (linkmap(6)) is refused with ioDataIntegrity: it needs a rebuild (D202).
      if s.volume, error == .ioDataIntegrity {
        locked { s.state = Self.rebuildState }
        log?("\(m.service): rebuild needed: its libraries changed since it was linked; build it again and `vx install` it")
        throw LaunchError("\(m.file):\(m.serviceLine): can't start '\(m.service)': \(Self.rebuildState)")
      }
      throw failed("process_start: \(error.rawValue)")
    }
    // The instance is recorded before its end can be seen: one that ends
    // at once is the supervisor's to mark, not ours to call running.
    let raw = process.raw
    mutex.lock()
    s.instances += 1
    s.state = "starting"
    s.process = .some(process)
    s.export = export
    s.awaitingReady = export != nil
    let instance = s.instances
    let unwanted = s.endAsked
    mutex.unlock()
    let borrowed = Handle(raw: raw)  // `s.process` owns it
    let bound = statusOf { () throws(Status) in
      try borrowed.bind(port: supervisor, key: Self.key(s.index, instance: instance), signals: Signals.terminated)
    }
    _ = borrowed.release()
    guard bound == nil else {
      killInstance(s, instance)
      throw failed("\(bound!.rawValue)")
    }
    // `end` came while this one was made.
    if unwanted { killInstance(s, instance) }
    return (instance, export)
  }

  /// The key an instance's end is queued under: its service's number and the
  /// instance's, so an end that isn't the current instance's can be told.
  /// A request to start or restart is the service's number alone.
  static func key(_ index: Int, instance: Int) -> UInt64 { UInt64(instance) << 32 | UInt64(index + 1) }

  /// Ends instance `instance` of `s` if it still runs: the instance a launch
  /// that didn't come to be ready is not left running. Its end is the
  /// supervisor's, as any.
  func killInstance(_ s: Service, _ instance: Int) {
    locked {
      guard s.instances == instance, let raw = s.process?.raw else { return }
      let p = Handle(raw: raw)  // borrowed: `process` still owns it
      _ = try? Sys.kill(p)
      _ = p.release()
    }
  }

  /// Waits for instance `instance` of `s` to answer on its export (the
  /// first open of its root, D65), if it exports, with no deadline: it
  /// answers, or its death closes the channel. Then those that use it reach
  /// it, and it is `running`. One that doesn't come to be ready is ended.
  func awaitReady(_ s: Service, instance: Int, export: Export?) throws(LaunchError) {
    let m = s.manifest
    defer { locked { if s.instances == instance { s.awaitingReady = false } } }
    let notReady = { (what: String) -> LaunchError in
      self.killInstance(s, instance)
      self.locked {
        guard s.instances == instance else { return }
        // An end already seen (an `end`, say) says how it went itself.
        if s.process != nil { s.state = "failed" }
        s.starting = false
      }
      return LaunchError("\(m.file):\(m.serviceLine): service '\(m.service)' \(what)")
    }
    if let export {
      // A line, once, if it is a long while: the clock says nothing else.
      _ = try? Thread.spawn { [self] in
        sleep(until: Clock.monotonic() + Self.stillWaiting)
        let waiting = locked { s.instances == instance && s.process != nil && NodeIPC.same(s.state, "starting") }
        if waiting { log?("\(m.service) is starting: still waiting for it to answer") }
      }.release()
      do throws(NodeIPC.NodeClient.Failure) { try export.ready() } catch {
        throw notReady("didn't answer on its export")
      }
      locked { export.answered = true }
    }
    let users = locked { s.usedBy }
    readied?(m.service)
    if let export {
      // Those using it reach the new instance from now on, and the
      // namespaces that mount it reconnect to it. A channel that can't be
      // opened is an instance that isn't one.
      for (svc, name, client, grants) in users {
        if m.perClient {
          guard let tree = Self.clientTree(export, client: client, grants: grants) else {
            throw notReady("refused the tree of '\(client)'")
          }
          svc.mount(name, tree, removeWhenGone: false)
        } else {
          do throws(NodeIPC.NodeClient.Failure) { svc.mount(name, try export.open([]), removeWhenGone: false) } catch {
            throw notReady("stopped answering on its export")
          }
        }
      }
      for (tree, name, subpath) in locked({ s.mountedBy }) {
        do throws(NodeIPC.NodeClient.Failure) {
          tree.mount(name, try export.open(subpath), removeWhenGone: false)
        } catch {
          // A path its new build dropped isn't the instance's fault.
          if case .transport = error { throw notReady("stopped answering on its export") }
        }
      }
    }
    // Running once all of them reach it: a client that waits for `running`
    // in status finds its mounts on the new instance, not the one gone.
    locked {
      guard s.instances == instance else { return }
      s.starting = false
      if s.process != nil { s.state = "running" }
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
      let raw = locked { grantableResources.first { $0.kind == r.kind }!.handle }
      startup.add(raw: try duplicate(raw, r.line), info: HandleType.info(HandleType.resource(r.kind)))
    }
    if m.debuglogLine != 0 {
      let d = locked { grantableDebuglog }
      startup.add(raw: try duplicate(d.ring, m.debuglogLine), info: HandleType.info(HandleType.vmoDebuglog))
      startup.add(raw: try duplicate(d.counter, m.debuglogLine), info: HandleType.info(HandleType.debuglogCounter))
    }
    if m.bootDataLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableBootData }), m.bootDataLine),
                  info: HandleType.info(HandleType.vmoBootData))
    }
    // `programs`: bootfs and a job; `libraries`: bootfs, for dlopen's lib/;
    // `bootfs`: bootfs, to serve (once, whichever gave it).
    if m.programsLine != 0 || m.librariesLine != 0 || m.bootfsLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableBootfs }), max(m.programsLine, m.librariesLine, m.bootfsLine)),
                  info: HandleType.info(HandleType.vmoBootfs))
    }
    if m.programsLine != 0 {
      do throws(Status) {
        startup.add(try Job.create(parent: s.job), info: HandleType.info(HandleType.jobDefault))
      } catch {
        throw m.error(m.programsLine, "can't make a job: \(error.rawValue)")
      }
    }
    // `jobs`: the launcher's own job, every service's and what each starts
    // under it (proc's, D79), as argument 1 of PA_JOB_DEFAULT.
    if m.jobsLine != 0 {
      startup.add(raw: try duplicate(job.raw, m.jobsLine), info: HandleType.info(HandleType.jobDefault, 1))
    }
    // `tracing`: the system resource's tracing range, as argument 1 of
    // PA_SYSTEM_RESOURCE (the whole range is argument 0).
    if m.tracingLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableTracing }), m.tracingLine),
                  info: HandleType.info(HandleType.resource(.system), 1))
    }
    // `info`: the INFO range, as argument 2.
    if m.infoLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableInfo }), m.infoLine),
                  info: HandleType.info(HandleType.resource(.system), 2))
    }
    // `profile`: the profile range, as argument 4; `gpupriority`: the GPU priority range, as argument 5 (D198).
    if m.profileLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableProfile }), m.profileLine),
                  info: HandleType.info(HandleType.resource(.system), 4))
    }
    if m.gpuPriorityLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableGPUPriority }), m.gpuPriorityLine),
                  info: HandleType.info(HandleType.resource(.system), 5))
    }
    // `cpucontrol`: the CPU range, as argument 9.
    if m.cpuControlLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableCPUControl }), m.cpuControlLine),
                  info: HandleType.info(HandleType.resource(.system), 9))
    }
    // `power`: the power range, as argument 6; `iommu`: the IOMMU range, 7; `msi`: the MSI range, 8.
    if m.powerLine != 0 {
      startup.add(raw: try duplicate(locked({ grantablePower }), m.powerLine),
                  info: HandleType.info(HandleType.resource(.system), 6))
    }
    if m.iommuLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableIOMMU }), m.iommuLine),
                  info: HandleType.info(HandleType.resource(.system), 7))
    }
    if m.msiLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableMSI }), m.msiLine),
                  info: HandleType.info(HandleType.resource(.system), 8))
    }
    // `reload`: the VMEX range, as argument 3.
    if m.reloadLine != 0 {
      startup.add(raw: try duplicate(locked({ grantableReload }), m.reloadLine),
                  info: HandleType.info(HandleType.resource(.system), 3))
    }
    // The UTC page: to read, and with `clock`, to write.
    let utc = locked { utcPage }
    if utc != 0 {
      startup.add(raw: try duplicate(utc, max(m.clockLine, m.serviceLine), [.read, .map, .transfer, .duplicate]),
                  info: HandleType.info(HandleType.vmoUTC, 0))
      if m.clockLine != 0 {
        startup.add(raw: try duplicate(utc, m.clockLine), info: HandleType.info(HandleType.vmoUTC, 1))
      }
    }
  }

  /// The namespace a manifest grants, in order: /svc (the services it uses),
  /// each mount, /srv (and the board to post to it).
  func mounts(for s: Service, into startup: Startup) throws(LaunchError) {
    let m = s.manifest
    if let svc = locked({ s.svc }) {
      do throws(Status) {
        let ends = try Channel.create()
        try svc.serve(ends.b)
        startup.mount(ends.a, at: "/svc")
      } catch {
        throw m.error(m.serviceLine, "can't serve /svc: \(error.rawValue)")
      }
    }
    let forwarders = locked { () -> NodeTree in
      if let tree = s.forwarders { return tree }
      let tree = NodeTree(dispatcher: dispatcher)
      s.forwarders = tree
      return tree
    }
    for (i, g) in m.grants.enumerated() where !g.viaSvc {
      if g.optional && service(g.service) == nil {
        print("launcher: \(m.service): \(g.path) left out, no service '\(g.service)'")
        continue
      }
      guard let target = service(g.service), let export = locked({ target.export }) else {
        throw m.error(g.line, "service '\(g.service)' isn't running")
      }
      let what = "can't open '\(([g.service] + g.subpath).joined(separator: "/"))'"
      guard g.subpath.count <= NodeIPC.maxWalk else { throw m.error(g.line, what) }
      // Its forwarder, made once and pointed at each new instance.
      let name = "\(i)"
      // Why an open failed (timed out, not found...) goes in the error.
      if forwarders.node(name) == nil {
        let channel: Handle
        do throws(NodeIPC.NodeClient.Failure) {
          channel = try export.open(g.subpath)
        } catch {
          if g.optional {
            print("launcher: \(m.service): \(g.path) left out, \(what): \(NamespaceError(error).text)")
            continue
          }
          throw m.error(g.line, what + ": " + NamespaceError(error).text)
        }
        forwarders.mount(name, channel, removeWhenGone: false)
        locked { target.mountedBy.append((forwarders, name, g.subpath)) }
      }
      guard let node = forwarders.node(name), let ends = try? Channel.create(),
        (try? forwarders.serve(ends.b, at: node)) != nil
      else {
        throw m.error(g.line, what)
      }
      let channel: Handle
      do throws(NodeIPC.NodeClient.Failure) {
        channel = try export.open(g.subpath)
      } catch {
        throw m.error(g.line, what + ": " + NamespaceError(error).text)
      }
      startup.mount(channel, at: g.path, g.placement, create: g.create, reconnect: ends.a)
    }
    if m.srv {
      do throws(Status) {
        let node = try Channel.create()
        try board.serveNode(node.b)
        startup.mount(node.a, at: "/srv")
        let posting = try Channel.create()
        try board.serveBoard(posting.b)
        startup.add(posting.a, info: HandleType.info(HandleType.srvBoard))
      } catch {
        throw m.error(m.serviceLine, "can't serve /srv: \(error.rawValue)")
      }
    }
  }

  // MARK: Supervising

  /// Starts an instance of `s` on a thread of its own, which waits for it to
  /// be ready (a service that is slow to answer holds up what uses it, not
  /// the supervisor's other work), and says how it went. `s.starting` is
  /// already claimed. `how` is what is said of it; a failure of a restart
  /// leaves it waiting for another service to start.
  func launchAway(_ s: Service, started how: String?, restart: Bool) {
    let spawned = try? Thread.spawn { [self] in
      let name = s.manifest.service
      do throws(LaunchError) {
        try launch(s)
        locked { waiting.removeAll { $0 === s } }
        if let how { log?("\(name) \(how)") }
        settle(s)
        retry()
      } catch {
        locked { s.starting = false }
        settle(s)
        if restart && !locked({ s.endAsked }) {
          log?("\(name) didn't restart: \(error.description); tried again when another starts")
          locked { if !waiting.contains(where: { $0 === s }) { waiting.append(s) } }
        } else {
          log?("\(name) didn't start: \(error.description)")
        }
      }
    }
    if let spawned { _ = spawned.release() } else { locked { s.starting = false } }
  }

  /// After a launch ends: what `start` or `restart` asked while it was under way,
  /// which the supervisor left for it. A running instance is ended for a restart
  /// asked, and its end restarts it; a stopped service is asked for again.
  func settle(_ s: Service) {
    let queue = locked { () -> Bool in
      guard !stopping, !s.removed, !s.starting else { return false }
      if let raw = s.process?.raw {
        s.startAsked = false
        if s.restartAsked {
          let p = Handle(raw: raw)  // borrowed: `process` still owns it
          _ = try? Sys.kill(p)
          _ = p.release()
        }
        return false
      }
      return s.startAsked || s.restartAsked
    }
    if queue { try? Port.queue(supervisor, Packet(key: UInt64(s.index + 1))) }
  }

  /// Starts again each service whose restart failed that can be started now:
  /// what it serves may be what another waited for.
  func retry() {
    var tried: [Service] = []
    while true {
      let next = locked { () -> Service? in
        guard !stopping,
          let w = waiting.first(where: { w in !w.starting && w.process == nil && !tried.contains { $0 === w } })
        else { return nil }
        w.starting = true
        return w
      }
      guard let s = next else { return }
      do throws(LaunchError) {
        try launch(s)
        locked { waiting.removeAll { $0 === s } }
        log?("\(s.manifest.service) restarted")
        settle(s)
        tried = []  // what it serves may be what another waited for
      } catch {
        locked { s.starting = false }
        settle(s)
        tried.append(s)
      }
    }
  }

  /// Waits for services to exit and restarts them as their manifests say.
  func supervise() {
    // Until `stop` asks for the end (key 0), and then until every service
    // has been seen to end, or the patience runs out.
    var deadline = infiniteDeadline
    while true {
      if deadline != infiniteDeadline && !locked({ services.contains { $0.process != nil } }) { break }
      guard let packet = try? Port.wait(supervisor, deadline: deadline) else { break }
      if packet.key == 0 {
        deadline = Clock.monotonic() + Launcher.endPatience
        continue
      }
      let index = Int(packet.key & 0xffff_ffff) - 1
      let instance = Int(packet.key >> 32)
      guard let s = locked({ index >= 0 && index < services.count ? services[index] : nil }) else { continue }
      if instance == 0 { asked(s) } else { ended(s, instance: instance) }
    }
  }

  /// A request to start or restart `s`, which isn't running: the packet
  /// carries no instance, so it is an end of none. One that arrives when the
  /// service runs or is starting has been met already.
  func asked(_ s: Service) {
    let how = locked { () -> (String, Bool)? in
      guard !stopping, !s.removed else {
        s.startAsked = false
        s.restartAsked = false
        return nil
      }
      // A launch under way settles what was asked meanwhile when it ends (`settle`).
      if s.starting { return nil }
      if s.process != nil {
        s.startAsked = false
        return nil
      }
      if s.startAsked {
        s.startAsked = false
        s.restartAsked = false
        s.starting = true
        return ("started", false)
      }
      if s.restartAsked {
        s.restartAsked = false
        s.starting = true
        return ("restarted", true)
      }
      return nil
    }
    if let (said, restart) = how { launchAway(s, started: said, restart: restart) }
  }

  /// The end of instance `instance` of `s`: restarted as its manifest says.
  /// An instance that isn't the current one (an end already seen, or one a
  /// later start replaced) is nobody's end.
  func ended(_ s: Service, instance: Int) {
    var code: Int64 = -1
    let restart = locked { () -> Bool? in
      guard s.instances == instance, s.process != nil else { return nil }
      code = s.returnCode() ?? -1
      s.process = nil
      s.state = "exited \(code)"
      guard !stopping else { return false }
      if s.endAsked { return false }
      if s.restartAsked {
        s.restartAsked = false
        return !s.awaitingReady
      }
      switch s.manifest.restart {
      case .never: return false
      case .onFailure: if code == 0 { return false }
      case .always: break
      }
      let now = Clock.monotonic()
      s.restarts = s.restarts.filter { now - $0 < Self.restartWindow } + [now]
      if s.restarts.count > Self.maxRestarts {
        s.state = "failed (restarted \(Self.maxRestarts) times in \(Self.restartWindow / 1_000_000_000) s)"
        return false
      }
      // A launch still in flight (it ended before it was ready) says how it
      // went itself.
      return !s.awaitingReady
    }
    guard let restart else { return }
    let name = s.manifest.service
    if !restart {
      // An end `stop`'s own kill made is what was asked: detail.
      if code == Int64(CROI_TASK_RETCODE_SYSCALL_KILL) && locked({ stopping }) {
        detail?("\(name) exited \(code)")
      } else {
        log?("\(name) exited \(code)")
      }
      return
    }
    log?("\(name) exited \(code), restarted")
    locked { s.starting = true }
    launchAway(s, started: nil, restart: true)
  }

  // MARK: Using it

  /// A new channel to the tree `launcher` grants, made the first time.
  public func controlChannel() throws(Status) -> Handle {
    let made = locked { () -> NodeTree? in control?.tree }
    let tree: NodeTree
    if let made {
      tree = made
    } else {
      let dispatcher = try IPCDispatcher()
      tree = NodeTree(dispatcher: dispatcher)
      // Strong captures (no unowned in tier 0): stop() removes the leaves.
      let nodes = [
        tree.text("status", read: { [self] in status }),
        tree.text("memory", read: { [self] in memory }),
        tree.text("about", read: { [self] in about }),
        tree.text("apps", read: { [self] in apps }),
        tree.text("ctl", read: { "" }, write: { [self] text throws(NodeError) in
          // A command a line (echo's newline ends one).
          for line in Directives.lines(Array(text.utf8)) {
            let words = Directives.words(line)
            if words.isEmpty { continue }
            // `start` takes arguments for the app; the rest take one name.
            guard words.count >= 2, words.count == 2 || `is`(words[0], "start") else { throw .invalid }
            do throws(LaunchError) {
              if `is`(words[0], "kill") {
                try kill(words[1])
              } else if `is`(words[0], "restart") {
                try restart(words[1])
              } else if `is`(words[0], "start") {
                try start(words[1], args: Array(words.dropFirst(2)))
              } else if `is`(words[0], "install") {
                try install(words[1])
              } else if `is`(words[0], "remove") {
                try remove(app: words[1])
              } else {
                throw LaunchError("bad command", kind: .invalid)
              }
            } catch {
              switch error.kind {
              case .invalid: throw .invalid
              case .denied: throw .denied
              default: throw .notFound
              }
            }
          }
        }),
      ]
      let thread = try Thread.spawn { try? dispatcher.run() }.release()
      locked { control = (dispatcher, tree, nodes, thread) }
    }
    let ends = try Channel.create()
    try tree.serve(ends.b)
    return ends.a
  }

  /// A client of a running service's tree, its calls bounded by
  /// `exportTimeout`: a service that hangs can't hold its caller. What is
  /// opened from it has no bound of its own.
  public func open(_ service: String) throws(LaunchError) -> NodeIPC.NodeClient {
    var client = NodeIPC.NodeClient(channel: try channel(to: service))
    client.connection.timeout = Self.exportTimeout
    return client
  }

  /// A channel to a running service's tree, to mount elsewhere. One that
  /// hasn't answered yet is waited for, `exportTimeout` at most.
  public func channel(to service: String) throws(LaunchError) -> Handle {
    guard let s = self.service(service) else { throw LaunchError("no running service '\(service)'") }
    let deadline = Clock.monotonic() + Self.exportTimeout
    while true {
      let (export, answered, coming) = locked { (s.export, s.export?.answered == true, s.process != nil || s.starting) }
      guard let export else { throw LaunchError("no running service '\(service)'") }
      if answered {
        do throws(NodeIPC.NodeClient.Failure) { return try export.open([]) } catch {
          throw LaunchError("service '\(service)' doesn't answer")
        }
      }
      guard coming, Clock.monotonic() < deadline else { throw LaunchError("service '\(service)' doesn't answer") }
      sleep(until: Clock.monotonic() + 2_000_000)
    }
  }

  /// Mounts the node `subpath` of `service`'s tree at `name` in `tree`, now
  /// if it has answered and again on each new instance of it. While the
  /// service is down the node stays, its calls failing `io`.
  public func mount(_ service: String, _ subpath: [String], in tree: NodeTree, at name: String) throws(LaunchError) {
    guard let s = self.service(service) else { throw LaunchError("no service '\(service)'") }
    let export = locked { () -> Export? in
      s.mountedBy.removeAll { m in m.tree === tree && NodeIPC.same(m.name, name) }
      s.mountedBy.append((tree, name, subpath))
      return s.export?.answered == true ? s.export : nil
    }
    guard let export else { return }
    do throws(NodeIPC.NodeClient.Failure) {
      tree.mount(name, try export.open(subpath), removeWhenGone: false)
    } catch {
      throw LaunchError("service '\(service)' doesn't answer")
    }
  }

  /// Mounts the node `subpath` of `provider`'s tree at `path` in the
  /// namespace `startup` gives `consumer`, which reconnects to it (the
  /// launcher's forwarder) when `provider` starts again.
  public func mount(_ provider: String, _ subpath: [String], into startup: Startup, at path: String,
                    for consumer: String) throws(LaunchError) {
    guard let user = self.service(consumer), self.service(provider) != nil else {
      throw LaunchError("no service '\(provider)'")
    }
    let forwarders = locked { () -> NodeTree in
      if let tree = user.forwarders { return tree }
      let tree = NodeTree(dispatcher: dispatcher)
      user.forwarders = tree
      return tree
    }
    var name = provider
    for part in subpath { name += "." + part }
    name += ".p"
    try mount(provider, subpath, in: forwarders, at: name)
    guard let node = forwarders.node(name), let ends = try? Channel.create(), (try? forwarders.serve(ends.b, at: node)) != nil
    else { throw LaunchError("service '\(provider)' doesn't answer") }
    var client = NodeIPC.NodeClient(channel: try channel(to: provider))
    client.connection.timeout = Self.exportTimeout
    let channel: Handle
    do throws(NodeIPC.NodeClient.Failure) {
      var at = ""
      for part in subpath { at += at.utf8.isEmpty ? part : "/" + part }
      channel = try client.open(at).takeChannel()
    } catch {
      throw LaunchError("service '\(provider)' doesn't answer")
    }
    startup.mount(channel, at: path, reconnect: ends.a)
  }

  /// Waits until `service`'s current instance ends, and gives its return
  /// code: for a boot that runs a client to its end (the native launcher's
  /// `launcher.until=`).
  public func waitForExit(_ service: String) throws(LaunchError) -> Int64 {
    let found = locked { () -> (Service, UInt32, Int)? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) }), let raw = s.process?.raw
      else { return nil }
      let borrowed = Handle(raw: raw)  // `process` still owns it
      let copy = try? borrowed.duplicate()
      _ = borrowed.release()
      guard let copy else { return nil }
      return (s, copy.release(), s.instances)
    }
    guard let (s, raw, instance) = found else { throw LaunchError("no running service '\(service)'") }
    let p = Handle(raw: raw)
    let code: Int64
    do throws(Status) {
      _ = try p.wait(for: Signals.terminated)
      code = try Process.info(p).returnCode
    } catch {
      throw LaunchError("can't wait for '\(service)': \(error.rawValue)")
    }
    // Until the supervisor has seen it too (it has dropped the instance, or
    // started the next), so `status` says it ended.
    let deadline = Clock.monotonic() + 1_000_000_000
    while locked({ s.process != nil && s.instances == instance }), Clock.monotonic() < deadline {
      sleep(until: Clock.monotonic() + 1_000_000)
    }
    return code
  }

  /// Kills a running service's process, as a crash would end it: its
  /// manifest's restart policy decides what happens next.
  public func kill(_ service: String) throws(LaunchError) {
    let killed = locked { () -> Bool in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }), let raw = s.process?.raw
      else { return false }
      let p = Handle(raw: raw)  // borrowed: `process` still owns it
      let ok = (try? Sys.kill(p)) != nil
      _ = p.release()
      return ok
    }
    if !killed { throw LaunchError("no running service '\(service)'") }
  }

  /// Ends a running service for good, whatever its restart policy, and
  /// returns once it is down, one whose next instance is being made too:
  /// devmgr's drivers before a warm boot, so that none touches its device
  /// again. `restart` starts it again.
  public func end(_ service: String) throws(LaunchError) {
    let s = try locked { () throws(LaunchError) -> Service in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }),
        s.process != nil || s.starting || s.startAsked || s.restartAsked || waiting.contains(where: { $0 === s })
      else { throw LaunchError("no running service '\(service)'") }
      s.endAsked = true
      s.startAsked = false
      s.restartAsked = false
      waiting.removeAll { $0 === s }
      return s
    }
    while true {
      // Killed under the lock, which the supervisor takes to close the
      // handle, and waited for on a duplicate of it: a kill always ends the
      // process. Stops if a `restart` came meanwhile.
      let raw = try locked { () throws(LaunchError) -> UInt32? in
        guard s.endAsked, let raw = s.process?.raw else { return nil }
        let borrowed = Handle(raw: raw)  // `process` still owns it
        let copy = try? borrowed.duplicate()
        guard copy != nil else {
          _ = borrowed.release()
          throw LaunchError("can't end '\(service)'")
        }
        _ = try? Sys.kill(borrowed)
        _ = borrowed.release()
        return copy!.release()
      }
      if let raw { _ = try? Handle(raw: raw).wait(for: Signals.terminated) }
      if !locked({ s.endAsked && s.starting }) { return }
      sleep(until: Clock.monotonic() + 1_000_000)
    }
  }

  /// Starts app `service` if it isn't running (D114), on the supervisor's
  /// thread as a restart is; one already running is left as it is.
  /// `args` follow the manifest's `arg` lines in the instance's arguments,
  /// and in those of each restart of it; a start of one that runs is
  /// ignored, its arguments too.
  public func start(_ service: String, args: [String] = []) throws(LaunchError) {
    let index = try locked { () throws(LaunchError) -> Int? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && $0.manifest.app != nil && !$0.removed })
      else {
        throw LaunchError("no app '\(service)'", kind: .notFound)
      }
      s.endAsked = false
      guard s.process == nil, !s.startAsked, !s.starting else { return nil }
      s.startAsked = true
      s.startArgs = args
      return s.index
    }
    if let index { try? Port.queue(supervisor, Packet(key: UInt64(index + 1))) }
  }

  /// Makes app `name` of the volume (D188) startable: its manifest is read
  /// from there, checked as bootfs's are, against the services there are,
  /// and for what an app on the volume may ask; its program is read, and
  /// must be allowed to run, each time it starts. An app already installed
  /// that isn't running is replaced by what the volume holds now.
  public func install(_ name: String) throws(LaunchError) {
    guard let volume else { throw LaunchError("this image has no volume to install from", kind: .notFound) }
    guard NodeIPC.isValidName(name), !NodeIPC.same(name, "..") else {
      throw LaunchError("bad app name '\(name)'", kind: .invalid)
    }
    let text = try volume.manifest(name)
    try add(app: name, manifest: text, granted: try volume.grants(name))
  }

  /// The checks and the bookkeeping of `install`, given the manifest.
  public func add(app name: String, manifest text: String, granted: [String] = []) throws(LaunchError) {
    installing.lock()
    defer { installing.unlock() }
    let m = try Manifest(file: "apps/\(name)/manifest", text: text)
    if let problem = m.volumeProblem(app: name, granted: granted) { throw problem }
    // The services there are now: not those a boot has yet to start, and
    // never another app on the volume that isn't installed.
    try m.checkUses { n in self.locked { self.services.first { !$0.removed && NodeIPC.same($0.manifest.service, n) }?.manifest } }
    if let volume { try volume.allowed(name, m.program) }
    let existing = locked { services.first { NodeIPC.same($0.manifest.service, name) } }
    if let existing {
      guard existing.volume else {
        throw LaunchError("\(m.file):\(m.serviceLine): service '\(name)' is bootfs's", kind: .denied)
      }
      let busy = locked { existing.process != nil || existing.startAsked || existing.starting }
      guard !busy else { throw LaunchError("app '\(name)' is running", kind: .denied) }
      locked {
        forget(existing)
        existing.manifest = m
        existing.removed = false
        existing.startArgs = []
        existing.state = "stopped"
      }
      return
    }
    let made: Handle
    do throws(Status) {
      made = try Job.create(parent: job)
      try? made.setName(name)
    } catch {
      throw LaunchError("\(m.file): can't make a job: \(error.rawValue)")
    }
    mutex.lock()
    let s = Service(m, index: services.count, job: made)
    s.volume = true
    s.state = "stopped"
    services.append(s)
    mutex.unlock()
  }

  /// Under the lock: what `s`'s manifest made, which another manifest
  /// doesn't keep: its /svc, its mounts' forwarders, and the places in the
  /// services it used where they pointed.
  func forget(_ s: Service) {
    let old = (svc: s.svc, forwarders: s.forwarders)
    s.svc = nil
    s.forwarders = nil
    for t in services {
      t.usedBy.removeAll { u in old.svc.map { $0 === u.svc } ?? false }
      t.mountedBy.removeAll { m in old.forwarders.map { $0 === m.tree } ?? false }
    }
  }

  /// Takes the stopped app `name` out of `apps` and `status`, until it is
  /// installed again.
  public func remove(app name: String) throws(LaunchError) {
    try locked { () throws(LaunchError) in
      guard let s = services.first(where: { $0.volume && !$0.removed && NodeIPC.same($0.manifest.service, name) }) else {
        throw LaunchError("no installed app '\(name)'", kind: .notFound)
      }
      guard s.process == nil, !s.startAsked, !s.starting else { throw LaunchError("app '\(name)' is running", kind: .denied) }
      forget(s)
      s.removed = true
      s.state = "removed"
    }
  }

  /// Starts a service again whatever its restart policy says, from a
  /// pushed build if there is one: a running one is killed first; one
  /// that has ended, or failed, starts now. Not counted against it.
  public func restart(_ service: String) throws(LaunchError) {
    let queued = try locked { () throws(LaunchError) -> Int? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }) else {
        throw LaunchError("no service '\(service)'")
      }
      s.endAsked = false
      s.restartAsked = true
      guard let raw = s.process?.raw else { return s.index }
      // Killed under the lock, which the supervisor takes to close the
      // handle; its end is what restarts it.
      let p = Handle(raw: raw)  // borrowed: `process` still owns it
      _ = try? Sys.kill(p)
      _ = p.release()
      return nil
    }
    // Not running: the supervisor starts it, a start as `start` asks.
    if let index = queued { try? Port.queue(supervisor, Packet(key: UInt64(index + 1))) }
  }

  /// How long `stop` waits to see every service end.
  public static let endPatience: Int64 = 2_000_000_000

  /// How long `stop` waits for each service's `shutdown` line.
  public static let shutdownPatience: Int64 = 5_000_000_000

  /// Writes each running service's `shutdown` line, the last started first
  /// (`stop`'s first part, and a restart's or power-off's, Machine.swift).
  func announceShutdown() {
    let asked = locked {
      services.reversed().compactMap { s -> (service: String, file: String, text: String)? in
        guard let d = s.manifest.shutdown, s.process != nil, s.export != nil else { return nil }
        return (s.manifest.service, d.file, d.text)
      }
    }
    for a in asked {
      guard let thread = try? Thread.spawn({ [self] in
        guard var client = try? open(a.service) else { return }
        _ = try? client.writeText(a.text + "\n", a.file)
      }) else { continue }
      _ = try? thread.wait(for: Signals.terminated, deadline: Clock.monotonic() + Launcher.shutdownPatience)
    }
  }

  /// Ends every service and the launcher's threads. First, each running
  /// service's `shutdown` line is written to its file, the last started
  /// first, while every service still runs (devmgr's stops the devices):
  /// each on a thread of its own, waited for `shutdownPatience` at most.
  public func stop() {
    locked { stopping = true }
    announceShutdown()
    stopMachineTree()
    if let statusNode { tree.remove(statusNode) }
    statusNode = nil
    if let c = locked({ control }) {
      for n in c.nodes { c.tree.remove(n) }
      c.dispatcher.stop()
      try? Thread.join(Handle(raw: c.thread))
      c.dispatcher.removeAll()
      locked { control = nil }
    }
    try? Sys.kill(job)
    guard running else { return }
    try? Port.queue(supervisor, Packet(key: 0))
    if supervisorThread != 0 { try? Thread.join(Handle(raw: supervisorThread)) }
    dispatcher.stop()
    if dispatcherThread != 0 { try? Thread.join(Handle(raw: dispatcherThread)) }
    supervisorThread = 0
    dispatcherThread = 0
    dispatcher.removeAll()
    env.stop()
    running = false
  }
}

/// The status `body` throws, or nil.
func statusOf(_ body: () throws(Status) -> Void) -> Status? {
  do throws(Status) {
    try body()
    return nil
  } catch {
    return error
  }
}
