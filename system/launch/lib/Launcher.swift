// SPDX-License-Identifier: BSD-3-Clause

// The launcher (architecture §3): reads manifests, starts a program per
// service, builds each program's namespace from what its manifest grants
// and nothing else, passes handles in, and restarts services by their
// manifests' policies.
//
// A program's start is its Startup (D65): its namespace as nsDir handles
// named in the names table, its export's serving end, the board, and what
// its other directives grant. An exporting service is ready when it
// answers on its export.
//
// A program's /svc is a tree the launcher serves for it, holding only the
// services it was granted. Each name there forwards to the service's
// current instance, so after a restart a client reconnects by opening the
// path again. Restarts happen on a supervisor thread, never the
// dispatcher's: a restart waits on the restarting service, which needs the
// dispatcher to answer for its /svc.
//
// This is the policy. What a service is to the kernel, how it is started
// and how its end is seen is the backing's: ../native on the system, over
// Athanor's domains; ../host in the host's tests, over the frozen Croi Sys.
// Both declare Worker, Instance, EndQueue, Place, Export, Backing and
// PowerSwitch, and the Launcher's methods that use them.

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
    let place: Place
    /// The current instance; nil once its end has been seen.
    var instance: Instance?
    var export: Export?
    /// What stands by to write its `shutdown` line (Standby.swift).
    var teller: Teller?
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
    /// The locked parts its instance's mounts are of (`fs's volume`), for which it may wait before it answers.
    var lockedOn: [String] = []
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
    /// It ended before it answered, under a policy that starts it again:
    /// the launch that waits for it asks for that once it has said so.
    var restartOwed = false
    var state = "not started"
    var instances = 0
    var restarts: [Int64] = []

    init(_ manifest: Manifest, index: Int, place: Place) {
      self.manifest = manifest
      self.index = index
      self.place = place
    }
  }

  /// A restart storm ends here: this many in `restartWindow`, and the
  /// service is left down.
  public static let maxRestarts = 5
  /// The state of an app of the volume that the loader refused for the libraries it was linked
  /// against (D202) or the kernel interface it was built for: the status line says it, and `apps` marks it `rebuild`.
  public static let rebuildState = "rebuild needed: built for another system"
  public static let restartWindow: Int64 = 30_000_000_000
  /// How long a call to a service that has answered waits for its reply.
  public static let exportTimeout: Int64 = 5_000_000_000
  /// How long a service starts before the log says it is still waited for.
  public static let stillWaiting: Int64 = 5_000_000_000

  /// What a manifest's `program` may name (no hashed collections in tier 0).
  let programs: [(name: String, entry: ProgramEntry)]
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

  /// The command line's words for programs: a boot image's service NAME gets,
  /// in its environment, those that begin `NAME.`.
  public var bootWords: [String] = []
  /// A line for the log: a service that exited, and what was done.
  public var log: (@Sendable (String) -> Void)?
  let dispatcher: IPCDispatcher
  let backing: Backing
  let supervisor: EndQueue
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
  var control: (dispatcher: IPCDispatcher, tree: NodeTree, nodes: [TreeNode], thread: Worker)?
  /// What `machine` grants (Machine.swift), made the same way.
  var machine: (dispatcher: IPCDispatcher, tree: NodeTree, nodes: [TreeNode], thread: Worker)?
  /// A restart or power-off has been asked: once.
  var machineAsked = false
  /// The services are being told that the machine goes down, or were: nothing is started from here on, whatever ends or
  /// is asked for, even where the command is refused then, since the devices were quieted.
  var goingDown = false
  /// The machine's commands under way, and whether one was refused because a device may run on past a reset.
  var commands = 0, staysUp = false
  /// The thread that stands by for a command, and what it was given (Standby.swift).
  var commandHand: Standby?
  var commandGiven: (@Sendable () -> Void)?
  let mutex = Lock()
  /// One install at a time: the check that a name is free and its service.
  let installing = Lock()
  var services: [Service] = []
  /// Services whose restart failed, perhaps for a service they use that was
  /// down too (cpu, whose net ended with it, its end seen first): each
  /// tried again whenever another starts, until it does.
  var waiting: [Service] = []
  /// The manifests the launch has yet to start, in order.
  var left: [Manifest] = []
  /// The mounts of services that hadn't answered, given out all the same (Later.swift).
  var laterMounts: [Later] = []
  /// The services whose waiting the log has told.
  var saidWhy: [String] = []
  var stopping = false
  /// Whether a service that ends before it answers is only that service's
  /// failure: the launch goes on, and what uses it finds it gone. Without
  /// it, the launch fails with it.
  public var tolerant = false
  /// The services marked `until` that haven't ended, the first nonzero code
  /// of those that have, and where the last one's end is told.
  var untilLeft = 0
  var untilCode: Int64 = 0
  let untilDone: EndQueue
  /// What an instance of the named service is given beyond its manifest's
  /// grants, added to its Startup afresh for each instance: devmgr's for a
  /// driver host, its device's handles and the mounts its class needs
  /// (a keyboard's /dev/kbin, D83). Set before `start`.
  public var extraStartup: ((String, Startup) -> Void)?
  /// The launcher's two threads.
  var dispatcherThread: Worker?
  var supervisorThread: Worker?
  var running = false

  init(programs: [(name: String, entry: ProgramEntry)], backing: Backing) throws(Status) {
    self.programs = programs
    self.backing = backing
    dispatcher = try IPCDispatcher()
    supervisor = try EndQueue()
    untilDone = try EndQueue()
    board = SrvBoard(dispatcher: dispatcher)
    env = try EnvGroups()
    boot = Self.bootID(try CPRNG.draw(count: 8))
    tree = NodeTree(dispatcher: dispatcher)
    // A strong capture (Embedded Swift has no unowned): stop() removes the
    // leaf, which ends the cycle.
    statusNode = tree.text("status", read: { [self] in status })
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

  /// Under the lock: no instance is started any more.
  var startsNothing: Bool { stopping || goingDown }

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
        let state = s.instance != nil ? "running" : NodeIPC.same(s.state, Self.rebuildState) ? "rebuild" : "stopped"
        var line = "\(m.service)\t\(m.app ?? m.service)\t\(state)\t\(kind)"
        if !m.icon.isEmpty { line += "\t\t" + (s.volume ? "/data/apps/\(m.service)/" : "/lib/icons/") + m.icon }
        return line + "\n"
      }
      .joined()
    }
  }

  /// What each service is, a line each, its fields separated by tabs: its number (its domain's task number, 0 when it isn't running; in the host's tests, its job's koid), its group (`apps` for an app, else
  /// the manifest's `group`, `desktop` or `system`), its name, its `describe` sentence and the services it uses, spaced (D218).
  public var about: String {
    locked { services.compactMap { s -> String? in
      guard let n = self.number(s) else { return nil }
      return Self.aboutLine(n, s.manifest)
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

  // MARK: Starting

  /// Reads the manifests and starts every service, each after those it
  /// uses are ready. Any error stops the launch, with its file and line.
  public func start(_ files: [(path: String, text: String)]) throws(LaunchError) {
    var manifests: [Manifest] = []
    for f in files { manifests.append(try Manifest(file: f.path, text: f.text)) }
    let order = try launchOrder(manifests, programs: programs.map { $0.name })
    for m in manifests { try checkGrantable(m) }
    locked { untilLeft = manifests.reduce(0) { $0 + ($1.untilLine != 0 ? 1 : 0) } }
    startThreads()
    // Started one after another, each as soon as it has begun, and waited for
    // on a thread of its own: only what uses a service, and at the end the
    // launch, wait for it. One that waits for a locked part of another
    // (Later.swift) holds up neither those after it nor who mounts it.
    let answers: EndQueue
    do throws(Status) { answers = try EndQueue() } catch { throw LaunchError("can't wait for services: \(error.rawValue)") }
    locked { left = order }
    var pending: [(name: String, key: UInt64, thread: Worker?, outcome: Readiness)] = []
    func unsettled(_ name: String) -> Bool {
      pending.contains { NodeIPC.same($0.name, name) } || locked { left.contains { NodeIPC.same($0.service, name) } }
    }
    /// The first there is to start now, past those a locked part holds; nil if an answer must come first.
    func next() -> Int? {
      let all = locked { left }
      for (i, m) in all.enumerated() {
        var blocked = !m.noteGroup.isEmpty && all.contains { NodeIPC.same($0.service, m.noteGroup) }, held = blocked && isHeld(m.noteGroup)
        for g in m.grants where !NodeIPC.same(g.service, "env") && unsettled(g.service) {
          let waits = isHeld(g.service)
          if waits && !g.viaSvc { continue }  // the mount waits, not the service
          blocked = true
          held = waits
          if !waits { break }
        }
        if !blocked { return i }
        if !held { return nil }
        saysWhy(m)
      }
      return nil
    }
    /// Waits for one to have answered, or not; a failure is the launch's.
    func settleOne() throws(LaunchError) {
      guard let key = answers.next(deadline: nil), let i = pending.firstIndex(where: { $0.key == key }) else {
        throw LaunchError("can't wait for services")
      }
      let p = pending.remove(at: i)
      p.thread?.join()
      if let error = p.outcome.lock.withLock({ p.outcome.error }) { throw error }
    }
    while !locked({ left.isEmpty }) {
      guard let i = next() else {
        try settleOne()
        continue
      }
      let m = locked { left.remove(at: i) }
      let service = try add(m)
      // An app waits to be asked for.
      if m.app != nil {
        locked { service.state = "stopped" }
        continue
      }
      let begun: (instance: Int, export: Export?)
      do throws(LaunchError) { begun = try begin(service) } catch {
        // One that can't have what it was granted (a volume that couldn't be
        // mounted) is that service's failure.
        guard tolerant else { throw error }
        log?(error.description)
        locked { service.state = "failed" }
        continue
      }
      let outcome = Readiness()
      let key = UInt64(service.index + 1)
      let thread = waiter(service, begun) { error in
        outcome.lock.withLock { outcome.error = error }
        answers.post(key)
      }
      pending.append((m.service, key, thread, outcome))
    }
    while !pending.isEmpty { try settleOne() }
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
    _ = waiter(service, try begin(service), answered)  // not waited for
  }

  /// Waits for an instance that has begun on a thread of its own, which
  /// hands how that went to `done`: the thread, or nil where there is none
  /// and it has been waited for here.
  private func waiter(_ service: Service, _ begun: (instance: Int, export: Export?),
                      _ done: @escaping @Sendable (LaunchError?) -> Void) -> Worker? {
    let wait: @Sendable () -> Void = { [self] in
      var failure: LaunchError?
      do throws(LaunchError) { try awaitReady(service, instance: begun.instance, export: begun.export) } catch {
        failure = error
      }
      if tolerant, let f = failure {
        // This service's failure, not the launch's.
        log?("\(service.manifest.service) \(f.kind == .ended ? "ended before it answered" : f.description)")
        failure = nil
      }
      done(failure)
      owed(service)
    }
    if let thread = try? Worker(wait) { return thread }
    wait()
    return nil
  }

  /// Asks for the start again that an end before the answer owed.
  func owed(_ s: Service) {
    let ask = locked { () -> Bool in
      guard s.restartOwed, !s.awaitingReady, !startsNothing else { return false }
      s.restartOwed = false
      s.restartAsked = true
      return true
    }
    if ask { supervisor.post(UInt64(s.index + 1)) }
  }

  /// A service made from `m`, with its place and its /svc; not yet started.
  private func add(_ m: Manifest) throws(LaunchError) -> Service {
    let service: Service
    do throws(Status) {
      let index = locked { services.count }
      service = Service(m, index: index, place: try place(m, index: index))
      locked { services.append(service) }
    } catch {
      throw LaunchError("\(m.file): can't make its place: \(error.rawValue)")
    }
    if m.grants.contains(where: { $0.viaSvc }) || m.launcherLine != 0 || m.machineLine != 0 || m.hotLine != 0 { try buildSvc(service) }
    return service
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
    dispatcherThread = try? Worker { [self] in _ = try? dispatcher.run() }
    supervisorThread = try? Worker { [self] in supervise() }
    startBacking()
  }

  /// Whether `name` names a tree of the launcher's own, which a manifest mounts as it does a service's.
  static func isOwnTree(_ name: String) -> Bool {
    for t in ownTrees where NodeIPC.same(t, name) { return true }
    return false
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
      if service(g.service) == nil && Self.isOwnTree(g.service) {
        do throws(Status) { svc.mount(g.name, try ownTree(g.service), removeWhenGone: false) } catch {
          throw s.manifest.error(g.line, "can't serve /svc/\(g.name): \(error.rawValue)")
        }
        continue
      }
      guard let target = service(g.service), let export = locked({ target.export }) else {
        if g.optional {
          note("\(s.manifest.service): /svc/\(g.name) left out, no service '\(g.service)' running")
          continue
        }
        throw s.manifest.error(g.line, "service '\(g.service)' isn't running")
      }
      let grants = s.manifest.grantLines.filter { NodeIPC.same($0.service, g.service) }.map { $0.words }
      if target.manifest.perClient {
        guard let tree = Self.clientTree(export, client: s.manifest.service, grants: grants) else {
          if g.optional {
            note("\(s.manifest.service): /svc/\(g.name) left out, '\(g.service)' refused its tree")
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
        svc.mount(g.name, try env.channel(), removeWhenGone: false)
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

  /// Starts an instance of `s`: its program, running; `awaitReady` is what
  /// says it is ready.
  func begin(_ s: Service) throws(LaunchError) -> (instance: Int, export: Export?) {
    locked { s.starting = true }
    up(s)
    do throws(LaunchError) { return try beginClaimed(s) } catch {
      refuseLater(s.manifest.service)
      locked { s.starting = false }
      down(s)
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
    let startup = Startup()
    startup.args = [m.service] + m.args + asked
    if let level = LogSpec.level(in: logSpecs, for: m.service, program: m.program) {
      startup.environment = ["LOG=" + level]
    }
    startup.environment += Self.floorWords
    // One that may run a launcher of its own (`programs`: devmgr) gets the
    // list too, for what it starts.
    if m.programsLine != 0 { startup.environment += logSpecs.map { LogSpec.word + $0 } }
    if !s.volume {
      let own = m.service + "."
      for w in bootWords where w.utf8.starts(with: own.utf8) { startup.environment.append(w) }
    }
    // An app on the volume builds its /svc when it first starts: the
    // services it uses may not have been there when it was installed.
    if s.volume, locked({ s.svc }) == nil, m.grants.contains(where: { $0.viaSvc }) || m.hotLine != 0 { try buildSvc(s) }
    var variables = EnvGroups.variables(m.environment)
    variables.removeAll { $0.name.utf8.elementsEqual("BOOT".utf8) }
    variables.append((name: "BOOT", elements: [boot]))
    startup.mount(try sys("its /env") { () throws(Status) in try env.channel(variables) }, at: "/env")
    var export: Export?
    if m.exports { export = try sys("its export") { () throws(Status) in try self.export(s, into: startup) } }
    try mounts(for: s, into: startup)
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
    // The one place an instance is made: none once the machine goes down, whoever asked and however long ago.
    if locked({ goingDown }) { throw failed("the machine is going down") }
    let made: Instance
    do throws(LaunchError) { made = try spawn(s, entry, startup) } catch {
      if s.volume, error.kind == .rebuild {
        locked { s.state = Self.rebuildState }
        log?("\(m.service) was built for another system or an older one: build it again and install it again")
        throw LaunchError("\(m.file):\(m.serviceLine): can't start '\(m.service)': \(Self.rebuildState)")
      }
      throw failed(error.description)
    }
    // The instance is recorded before its end can be seen: one that ends
    // at once is the supervisor's to mark, not ours to call running.
    mutex.lock()
    s.instances += 1
    s.state = "starting"
    s.instance = made
    s.export = export
    s.awaitingReady = export != nil
    let instance = s.instances
    let unwanted = s.endAsked || (goingDown && !holdsRoot(s))
    mutex.unlock()
    if let error = statusOf({ () throws(Status) in try supervisor.watch(made, Self.key(s.index, instance: instance)) }) {
      killInstance(s, instance)
      throw failed("its end can't be watched: \(error.rawValue)")
    }
    // `end` came while this one was made, or the machine began to go down.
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
    if holdsRoot(s) {
      if locked({ !stopping && s.instances == instance && s.instance != nil }) { resetMachine("\(s.manifest.service) didn't come to be ready") }
      return
    }
    locked {
      if s.instances == instance { s.instance?.kill() }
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
      self.refuseLater(m.service)
      self.killInstance(s, instance)
      let gone = self.locked { () -> Bool in
        guard s.instances == instance else { return true }
        // An end already seen (an `end`, say) says how it went itself.
        let ended = s.instance == nil || export?.over == true
        if s.instance != nil { s.state = "failed" }
        s.starting = false
        return ended
      }
      return LaunchError("\(m.file):\(m.serviceLine): service '\(m.service)' \(what)", kind: gone ? .ended : .other)
    }
    if let export {
      // A line, once, if it is a long while: the clock says nothing else.
      later(Self.stillWaiting) { [self] in
        let waiting = locked { s.instances == instance && s.instance != nil && NodeIPC.same(s.state, "starting") }
        if waiting { log?("\(m.service) is starting: " + (whyHeld(m.service).map { "it waits for " + $0 } ?? "still waiting for it to answer")) }
      }
      guard export.ready() else { throw notReady("didn't answer on its export") }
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
          try point(tree, name, at: subpath, of: s, export)
        } catch {
          // A path its new build dropped isn't the instance's fault.
          if case .transport = error { throw notReady("stopped answering on its export") }
        }
      }
      pointLater(s, export)
    }
    // Running once all of them reach it: a client that waits for `running`
    // in status finds its mounts on the new instance, not the one gone.
    locked {
      guard s.instances == instance else { return }
      s.starting = false
      if s.instance != nil { s.state = "running" }
    }
    standBy(s)
  }

  /// The namespace a manifest grants, in order: /svc (the services it uses),
  /// each mount, /srv (and the board to post to it).
  func mounts(for s: Service, into startup: Startup) throws(LaunchError) {
    let m = s.manifest
    if let svc = locked({ s.svc }) {
      do throws(Status) {
        startup.mount(try served(svc), at: "/svc")
      } catch {
        throw m.error(m.serviceLine, "can't serve /svc: \(error.rawValue)")
      }
    }
    let forwarders = self.forwarders(of: s)
    for (i, g) in m.grants.enumerated() where !g.viaSvc {
      if service(g.service) == nil && Self.isOwnTree(g.service) {
        guard g.subpath.isEmpty else { throw m.error(g.line, "'\(g.service)' is mounted whole") }
        do throws(Status) { startup.mount(try ownTree(g.service), at: g.path, g.placement, create: g.create) } catch {
          throw m.error(g.line, "can't serve \(g.path): \(error.rawValue)")
        }
        continue
      }
      if g.optional && service(g.service) == nil {
        note("\(m.service): \(g.path) left out, no service '\(g.service)'")
        continue
      }
      if isComing(g.service) {
        do throws(Status) { try mountLater(g, "\(i)", forwarders, into: startup) } catch {
          throw m.error(g.line, "can't mount '\(g.service)': \(error.rawValue)")
        }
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
        do throws(NodeIPC.NodeClient.Failure) {
          try point(forwarders, name, at: g.subpath, of: target, export, for: s)
        } catch {
          if g.optional {
            note("\(m.service): \(g.path) left out, \(what): \(NamespaceError(error).text)")
            continue
          }
          throw m.error(g.line, what + ": " + NamespaceError(error).text)
        }
        locked { target.mountedBy.append((forwarders, name, g.subpath)) }
      }
      guard let node = forwarders.node(name), let forwarder = try? served(forwarders, at: node) else {
        throw m.error(g.line, what)
      }
      do throws(NodeIPC.NodeClient.Failure) { try mount(g, of: export, through: forwarder, into: startup) } catch {
        throw m.error(g.line, what + ": " + NamespaceError(error).text)
      }
    }
    if m.srv {
      do throws(Status) {
        let node = try dispatcher.pair()
        try board.serveNode(node.b)
        startup.mount(node.a, at: "/srv")
        let posting = try dispatcher.pair()
        try board.serveBoard(posting.b)
        startup.add(posting.a, info: HandleType.info(HandleType.srvBoard))
      } catch {
        throw m.error(m.serviceLine, "can't serve /srv: \(error.rawValue)")
      }
    }
  }

  /// A new channel to `node` (or the root) of a tree the launcher's dispatcher serves.
  func served(_ tree: NodeTree, at node: TreeNode? = nil) throws(Status) -> Handle {
    let ends = try dispatcher.pair()
    try tree.serve(ends.b, at: node ?? tree.root)
    return ends.a
  }

  /// The tree of `s`'s mounts' forwarders, made the first time.
  func forwarders(of s: Service) -> NodeTree {
    locked {
      if let tree = s.forwarders { return tree }
      let tree = NodeTree(dispatcher: dispatcher)
      s.forwarders = tree
      return tree
    }
  }

  // MARK: Supervising

  /// Starts an instance of `s` on a thread of its own, which waits for it to
  /// be ready (a service that is slow to answer holds up what uses it, not
  /// the supervisor's other work), and says how it went. `s.starting` is
  /// already claimed. `how` is what is said of it; a failure of a restart
  /// leaves it waiting for another service to start.
  func launchAway(_ s: Service, started how: String?, restart: Bool) {
    let spawned = try? Worker { [self] in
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
        if restart && !locked({ s.endAsked || goingDown }) {
          log?("\(name) didn't restart: \(error.description); tried again when another starts")
          locked { if !waiting.contains(where: { $0 === s }) { waiting.append(s) } }
        } else {
          log?("\(name) didn't start: \(error.description)")
        }
      }
      owed(s)
    }
    if spawned == nil { locked { s.starting = false } }
  }

  /// After a launch ends: what `start` or `restart` asked while it was under way,
  /// which the supervisor left for it. A running instance is ended for a restart
  /// asked, and its end restarts it; a stopped service is asked for again.
  func settle(_ s: Service) {
    let queue = locked { () -> Bool in
      guard !startsNothing, !s.removed, !s.starting else { return false }
      if let instance = s.instance {
        s.startAsked = false
        if s.restartAsked { instance.kill() }
        return false
      }
      return s.startAsked || s.restartAsked
    }
    if queue { supervisor.post(UInt64(s.index + 1)) }
  }

  /// Starts again each service whose restart failed that can be started now:
  /// what it serves may be what another waited for.
  func retry() {
    var tried: [Service] = []
    while true {
      let next = locked { () -> Service? in
        guard !startsNothing,
          let w = waiting.first(where: { w in !w.starting && w.instance == nil && !tried.contains { $0 === w } })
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
    var deadline: Int64? = nil
    while true {
      if deadline != nil && !locked({ services.contains { $0.instance != nil } }) { break }
      guard let key = supervisor.next(deadline: deadline) else { break }
      if key == 0 {
        deadline = Clock.monotonic() + Launcher.endPatience
        continue
      }
      let index = Int(key & 0xffff_ffff) - 1
      let instance = Int(key >> 32)
      guard let s = locked({ index >= 0 && index < services.count ? services[index] : nil }) else { continue }
      if instance == 0 { asked(s) } else { ended(s, instance: instance) }
    }
  }

  /// A request to start or restart `s`, which isn't running: the packet
  /// carries no instance, so it is an end of none. One that arrives when the
  /// service runs or is starting has been met already.
  func asked(_ s: Service) {
    let how = locked { () -> (String, Bool)? in
      guard !startsNothing, !s.removed else {
        s.startAsked = false
        s.restartAsked = false
        return nil
      }
      // A launch under way settles what was asked meanwhile when it ends (`settle`).
      if s.starting { return nil }
      if s.instance != nil {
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
    var storm = false, last = false
    // Its devices still use the memory that has just come free, and only a
    // reset stops them now: nothing is waited for. (An `until` service's end
    // is the launch's; as the launcher stops, `stop` or a power-off sees to it.)
    if holdsRoot(s), s.manifest.untilLine == 0, locked({ !stopping && s.instances == instance && s.instance != nil }) {
      resetMachine("\(s.manifest.service) ended")
    }
    // Before anything can start another: what this one was handed comes back.
    if locked({ s.instances == instance && s.instance != nil }) { release(s) }
    let restart = locked { () -> Bool? in
      guard s.instances == instance, let made = s.instance else { return nil }
      code = made.returnCode ?? -1
      s.instance = nil
      s.export?.ended()
      s.teller?.standby.leave()
      s.teller = nil
      s.state = "exited \(code)"
      guard !stopping else { return false }
      // The launch's own end is made of these: never restarted.
      if s.manifest.untilLine != 0 {
        if code != 0 && untilCode == 0 { untilCode = code }
        if untilLeft > 0 {
          untilLeft -= 1
          last = untilLeft == 0
        }
        return false
      }
      if s.endAsked || goingDown { return false }
      if s.restartAsked {
        s.restartAsked = false
        return again(s)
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
        storm = true
        return false
      }
      return again(s)
    }
    guard let restart else { return }
    let name = s.manifest.service
    if !restart {
      down(s)
      // An end `stop`'s own kill made is what was asked: detail.
      if code == Instance.killedCode && locked({ stopping }) {
        detail?("\(name) exited \(code)")
      } else if s.manifest.untilLine != 0 {
        log?("\(name) ended with \(code)")
      } else if storm {
        log?("\(name) left failed: exited \(code), \(Self.maxRestarts) restarts within \(Self.restartWindow / 1_000_000_000) seconds")
      } else {
        log?("\(name) exited \(code)")
      }
      if last { untilDone.post(1) }
      return
    }
    log?("\(name) exited \(code), restarted")
    locked { s.starting = true }
    launchAway(s, started: nil, restart: true)
  }

  /// Under the lock: whether an end that is to be restarted is restarted
  /// now. A launch still in flight (it ended before it was ready) says how
  /// it went itself, and, where that isn't the launch's failure, asks for
  /// the start.
  func again(_ s: Service) -> Bool {
    guard s.awaitingReady else { return true }
    if tolerant { s.restartOwed = true }
    return false
  }

  /// Waits until every service marked `until` has ended: the first nonzero
  /// code of theirs, or 0. One caller, once; at once if there is none.
  public func waitForUntil() -> Int64 {
    if locked({ untilLeft > 0 }) { _ = untilDone.next(deadline: nil) }
    return locked { untilCode }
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
      ] + controlNodes(tree)
      let thread = try Worker { _ = try? dispatcher.run() }
      locked { control = (dispatcher, tree, nodes, thread) }
    }
    guard let serving = locked({ control?.dispatcher }) else { throw .badHandle }
    let ends = try serving.pair()
    try tree.serve(ends.b)
    return ends.a
  }

  /// A client of a running service's tree, its calls bounded by
  /// `exportTimeout`: a service that hangs can't hold its caller. What is
  /// opened from it has no bound of its own.
  public func open(_ service: String) throws(LaunchError) -> NodeIPC.NodeClient {
    var client = NodeIPC.NodeClient(channel: try channel(to: service))
    bound(&client)
    return client
  }

  /// A channel to a running service's tree, to mount elsewhere. One that
  /// hasn't answered yet is waited for, `exportTimeout` at most.
  public func channel(to service: String) throws(LaunchError) -> Handle {
    guard let s = self.service(service) else { throw LaunchError("no running service '\(service)'") }
    let deadline = Clock.monotonic() + Self.exportTimeout
    while true {
      let (export, answered, coming) = locked { (s.export, s.export?.answered == true, s.instance != nil || s.starting) }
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
    let forwarders = self.forwarders(of: user)
    var name = provider
    for part in subpath { name += "." + part }
    name += ".p"
    try mount(provider, subpath, in: forwarders, at: name)
    guard let node = forwarders.node(name), let forwarder = try? served(forwarders, at: node)
    else { throw LaunchError("service '\(provider)' doesn't answer") }
    var client = NodeIPC.NodeClient(channel: try channel(to: provider))
    bound(&client)
    let channel: Handle
    do throws(NodeIPC.NodeClient.Failure) {
      var at = ""
      for part in subpath { at += at.utf8.isEmpty ? part : "/" + part }
      channel = try client.open(at).takeChannel()
    } catch {
      throw LaunchError("service '\(provider)' doesn't answer")
    }
    mount(channel, at: path, through: forwarder, into: startup)
  }

  /// Waits until `service`'s current instance ends, and gives its return
  /// code: for a boot that runs a client to its end.
  public func waitForExit(_ service: String) throws(LaunchError) -> Int64 {
    let found = locked { () -> (Service, Instance, Int)? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) }), let i = s.instance else { return nil }
      return (s, i, s.instances)
    }
    guard let (s, made, instance) = found else { throw LaunchError("no running service '\(service)'") }
    do throws(Status) { try made.waitForEnd() } catch {
      throw LaunchError("can't wait for '\(service)': \(error.rawValue)")
    }
    guard let code = made.returnCode else { throw LaunchError("can't wait for '\(service)'") }
    // Until the supervisor has seen it too (it has dropped the instance, or
    // started the next), so `status` says it ended.
    let deadline = Clock.monotonic() + 1_000_000_000
    while locked({ s.instance != nil && s.instances == instance }), Clock.monotonic() < deadline {
      sleep(until: Clock.monotonic() + 1_000_000)
    }
    return code
  }

  /// Kills a running service's program, as a crash would end it: its
  /// manifest's restart policy decides what happens next.
  /// The one that holds the hardware is refused: its devices would go on
  /// with memory that is nobody's.
  public func kill(_ service: String) throws(LaunchError) {
    try refuseRoot(service, "kill")
    let killed = locked { () -> Bool in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }) else { return false }
      return s.instance?.kill() ?? false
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
        s.instance != nil || s.starting || s.startAsked || s.restartAsked || waiting.contains(where: { $0 === s })
      else { throw LaunchError("no running service '\(service)'") }
      s.endAsked = true
      s.startAsked = false
      s.restartAsked = false
      waiting.removeAll { $0 === s }
      return s
    }
    while true {
      // Waited for outside the lock, which the supervisor takes to see its
      // end: a kill always ends the program. Stops if a `restart` came
      // meanwhile.
      let made = locked { () -> Instance? in
        guard s.endAsked, let i = s.instance else { return nil }
        i.kill()
        return i
      }
      if let made { _ = try? made.waitForEnd() }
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
      guard s.instance == nil, !s.startAsked, !s.starting else { return nil }
      s.startAsked = true
      s.startArgs = args
      return s.index
    }
    if let index { supervisor.post(UInt64(index + 1)) }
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
    if m.hotLine != 0, let volume, volume.hot == nil {
      throw LaunchError("\(m.file):\(m.hotLine): 'hot': this system doesn't hot reload the volume's apps", kind: .denied)
    }
    // The services there are now: not those a boot has yet to start, and
    // never another app on the volume that isn't installed.
    try m.checkUses { n in self.locked { self.services.first { !$0.removed && NodeIPC.same($0.manifest.service, n) }?.manifest } }
    if let volume { try volume.allowed(name, m.program) }
    let existing = locked { services.first { NodeIPC.same($0.manifest.service, name) } }
    if let existing {
      guard existing.volume else {
        throw LaunchError("\(m.file):\(m.serviceLine): service '\(name)' is bootfs's", kind: .denied)
      }
      let busy = locked { existing.instance != nil || existing.startAsked || existing.starting }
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
    do throws(Status) {
      let index = locked { services.count }
      let s = Service(m, index: index, place: try place(m, index: index))
      s.volume = true
      s.state = "stopped"
      locked { services.append(s) }
    } catch {
      throw LaunchError("\(m.file): can't make its place: \(error.rawValue)")
    }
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
      guard s.instance == nil, !s.startAsked, !s.starting else { throw LaunchError("app '\(name)' is running", kind: .denied) }
      forget(s)
      s.removed = true
      s.state = "removed"
    }
  }

  /// Starts a service again whatever its restart policy says, from a
  /// pushed build if there is one: a running one is killed first; one
  /// that has ended, or failed, starts now. Not counted against it.
  /// Refused as `kill` is.
  public func restart(_ service: String) throws(LaunchError) {
    try refuseRoot(service, "restart")
    let queued = try locked { () throws(LaunchError) -> Int? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }) else {
        throw LaunchError("no service '\(service)'")
      }
      s.endAsked = false
      s.restartAsked = true
      guard let instance = s.instance else { return s.index }
      // Its end is what restarts it.
      instance.kill()
      return nil
    }
    // Not running: the supervisor starts it, a start as `start` asks.
    if let index = queued { supervisor.post(UInt64(index + 1)) }
  }

  /// Refuses to end the service that holds the hardware by a command.
  func refuseRoot(_ service: String, _ what: String) throws(LaunchError) {
    guard let s = self.service(service), holdsRoot(s) else { return }
    log?("\(service): \(what) refused: it holds the hardware; reboot instead")
    throw LaunchError("'\(service)' holds the hardware: reboot instead", kind: .denied)
  }

  /// How long `stop` waits to see every service end.
  public static let endPatience: Int64 = 2_000_000_000

  /// How long each service has for its `shutdown` line, on the monotonic clock:
  /// it is waited for until it answers or ends, for a commit or a slow device
  /// cut short is a loss; the wait is said in the log after the first, and
  /// `last` is only so that a stuck one can't hold a restart for good. In the
  /// launcher, for a test to set.
  var shutdownPatience: (said: Int64, last: Int64) = (5_000_000_000, 60_000_000_000)

  /// What a service made of its `shutdown` line: it took it, or not, and what
  /// its file then says of that, "" where it says nothing or didn't answer.
  enum ShutdownAnswer: Equatable, Sendable { case taken, not(String) }

  /// Writes each running service's `shutdown` line, the last started first
  /// (`stop`'s first part, and a restart's or power-off's, Machine.swift).
  /// The services that didn't take theirs in time, or refused it.
  @discardableResult
  func announceShutdown() -> [(service: String, says: String)] {
    let asked = locked {
      services.reversed().compactMap { s -> (service: String, file: String, text: String)? in
        guard let d = s.manifest.shutdown, s.instance != nil, s.export != nil else { return nil }
        return (s.manifest.service, d.file, d.text)
      }
    }
    var untaken: [(service: String, says: String)] = []
    for a in asked {
      if case .not(let says) = tell(a.service, a.file, a.text, last: shutdownPatience.last) { untaken.append((a.service, says)) }
    }
    return untaken
  }

  /// Writes `text` to `service`'s `file` on a thread of its own, waited for
  /// until it answers or ends, `last` nanoseconds at the last.
  func tell(_ service: String, _ file: String, _ text: String, last: Int64) -> ShutdownAnswer {
    // The one that stands by; told already, or for a service that has none, another.
    let kept = locked { () -> Teller? in
      guard let s = services.first(where: { NodeIPC.same($0.manifest.service, service) && !$0.removed }) else { return nil }
      defer { s.teller = nil }
      return s.teller
    }
    guard let teller = kept ?? (try? Teller(self, service, file, text)) else {
      log?("\(service) can't be told its shutdown line: no thread to do it")
      return .not("")
    }
    let answer = teller.answer, thread = teller.standby.thread
    teller.standby.go()
    do {
      let start = Clock.monotonic()
      thread.join(deadline: start + min(shutdownPatience.said, last))
      if answer.withLock({ $0 == nil }), last > shutdownPatience.said {
        log?("waiting for \(service) to take its shutdown line")
        thread.join(deadline: start + last)
        if answer.withLock({ $0 == nil }) { log?("\(service) hasn't answered its shutdown line in \(last / 1_000_000_000) s: going on without it") }
      }
    }
    guard let its = answer.withLock({ $0 }) else { return .not("") }
    if let s = self.service(service) { standBy(s) }
    return its
  }

  /// What the one that holds the hardware has said of its devices, by its
  /// `shutdown` line: all quiet; some may still write memory, all of which the
  /// machine's reset stops (each line of its file `<device> reset`); or
  /// neither, so that one may run on past the reset.
  enum Devices: Equatable, Sendable {
    case quiet, resetStops, mayRunOn
    init(_ answer: ShutdownAnswer) {
      self = .quiet
      guard case .not(let says) = answer else { return }
      self = .mayRunOn
      var any = false
      for line in says.split(separator: "\n") {
        guard line.utf8.count > 6, line.utf8.suffix(6).elementsEqual(" reset".utf8) else { return }
        any = true
      }
      if any { self = .resetStops }
    }
  }

  /// That, of the one that holds the hardware, once the services were told:
  /// `untaken` those that didn't take their line. Nil where nobody does.
  func devices(_ untaken: [(service: String, says: String)]) -> (holder: String, say: Devices)? {
    for s in locked({ services }) where holdsRoot(s) {
      let name = s.manifest.service
      if locked({ s.instance == nil }) { return (name, .mayRunOn) }
      for u in untaken where NodeIPC.same(u.service, name) { return (name, Devices(.not(u.says))) }
      return (name, .quiet)
    }
    return nil
  }

  /// Ends every service and the launcher's threads. First, each running
  /// service's `shutdown` line is written to its file, the last started
  /// first, while every service still runs (devmgr's stops the devices):
  /// each on a thread of its own, waited for as `shutdownPatience` says.
  public func stop() {
    locked { stopping = true }
    for u in announceShutdown() {
      // Its devices aren't quiet: its end would free memory they use.
      if let s = service(u.service), holdsRoot(s) { resetMachine("\(u.service) didn't take its shutdown line", devices: Devices(.not(u.says))) }
    }
    stopMachineTree()
    dismiss()
    if let statusNode { tree.remove(statusNode) }
    statusNode = nil
    if let c = locked({ control }) {
      for n in c.nodes { c.tree.remove(n) }
      c.dispatcher.stop()
      c.thread.join()
      c.dispatcher.removeAll()
      locked { control = nil }
    }
    killAll()
    guard running else { return }
    supervisor.post(0)
    supervisorThread?.join()
    dispatcher.stop()
    dispatcherThread?.join()
    supervisorThread = nil
    dispatcherThread = nil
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
