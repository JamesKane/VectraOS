// SPDX-License-Identifier: BSD-3-Clause

// rc's machine: its programs are the boot image's (bin/NAME, which /bin/NAME
// names) and any other ELF file its namespace names, a volume's say, each started in a domain of its own with its descriptors (Sys's
// ChildStdio: a ring per descriptor, one way, D46) and rc's namespace in
// its startup (D65). A child gets each descriptor rc's table has for it,
// fd 2 (unless it is 1's stream: Rc.given) and any above it too (up to
// td_stdio.h's limits); one writer per
// ring: rc relays, a thread a descriptor, between a child's ring and the
// stream rc's descriptor names (a pipe, a file, a backquote's capture,
// rc's own). Both ends of a pipe are therefore rc's: it is a queue (Pipe.swift),
// its writer's closing its reader's end. When what a program writes into has
// no reader left, its relay lets the ring go, and the program's next write
// ends it with a note (note(2)): so a pipeline's reader ends its writers.
// A child given rc's own stdin reads an empty one, since
// a relay would take the terminal's next line from rc (rc on a /dev/cons
// shares its terminal: Terminal.swift, which lends it to the program
// instead). <{} and >{} name a pipe's end /dev/fd/N, N one
// of rc's numbers (32 to 63), which the child is given at N.

import FDIO
import Fs
import IPC
import Loader
import Node
import Rc
import Sys
import TDNative

/// A thread of rc's that can be waited for: a Signal says that it has
/// ended, since a thread's end can't itself be waited for.
final class Relay: @unchecked Sendable {
  let done: Handle

  init(_ body: @escaping @Sendable () -> Void) throws(Status) {
    done = try Signal.create()
    let its = try done.duplicate(Rights.raise).release()
    do throws(Status) {
      _ = try Thread.spawn {
        body()
        let signal = Handle(raw: its)
        try? Signal.raise(signal, 1)
        _ = consume signal
      }
    } catch {
      close(raw: its)
      throw error
    }
  }

  /// Waits until it has ended: once, by one thread.
  func join() { _ = try? Signal.wait(done, mask: 1) }
}

/// One of fdio's files.
final class FileStream: RcStream {
  var fd: Int32
  let source: Bool?
  init(_ fd: Int32, reads: Bool?) {
    self.fd = fd
    source = reads
  }
  func write(_ bytes: [UInt8]) { _ = written(bytes) }
  /// All of `bytes`, or why not: fdio's error as Plan 9 words it.
  func written(_ bytes: [UInt8]) -> String? {
    guard fd >= 0 else { return Errno.badDescriptor.text }
    var done = 0
    while done < bytes.count {
      let fd = self.fd
      let r = bytes[done...].withUnsafeBytes { b in FDIO.write(fd, b) }
      switch r {
      case .success(let n) where n > 0: done += n
      case .success: return Errno.io.text
      case .failure(let e): return e.text
      }
    }
    return nil
  }
  func read() -> [UInt8]? {
    guard fd >= 0 else { return nil }
    var buffer = [UInt8](repeating: 0, count: 8192)
    let n = buffer.withUnsafeMutableBytes { b in (try? FDIO.read(fd, into: b).get()) ?? 0 }
    return n > 0 ? Array(buffer[0..<n]) : nil
  }
  func close() {
    if fd >= 0 { _ = FDIO.close(fd) }
    fd = -1
  }
}

/// A started program, its descriptors, the threads relaying them, and its
/// exit string's page (D72).
final class Job: RcJob {
  let program: Spawned
  let stdio: ChildStdio
  var relays: [Relay]
  let said: ExitString
  /// The exit code of a program a note ended.
  static let killed: UInt64 = 130
  /// The note that ended it (NoteQueue's, with its lock).
  var note: String? = nil
  /// Its name, as Plan 9's kernel keeps a process's text.
  let name: String
  /// Its number ($apid).
  let id: UInt64
  /// Its stdin, while it has the terminal (Terminal.swift).
  var lent: ChildStream? = nil
  init(_ program: Spawned, name: String, stdio: ChildStdio, relays: [Relay], said: consuming ExitString) {
    id = Numbers.next()
    self.program = program
    self.name = name
    self.stdio = stdio
    self.relays = relays
    self.said = said
  }
  /// An ended program's domain goes with its last handle.
  deinit { close(raw: program.domain) }

  /// Its status as Plan 9's wait message gives it: "" if it succeeded,
  /// else `name pid: why`, why its exit string or the note it died of
  /// (or, if it said nothing, its code).
  func wait() -> String {
    let code = Int64(bitPattern: program.exitCode())
    let note = NoteQueue.shared.done(self)
    if let lent { Terminal.current?.reclaim(lent) }
    lent = nil
    for r in relays { r.join() }
    relays.removeAll()
    var why = said.read()
    if why.isEmpty, code == Int64(Self.killed), let note { why = note }
    if why.isEmpty && code != 0 { why = String(code) }
    return why.isEmpty ? "" : name + " " + String(id) + ": " + why
  }
}

/// The numbers rc gives what it starts ($apid), from 2: threads of its own
/// as well as programs, so not the kernel's.
enum Numbers {
  static let last = Locked<UInt64>(1)
  static func next() -> UInt64 {
    last.withLock { n in
      n += 1
      return n
    }
  }
}

/// rc's machine. A program is a file of the boot image, `bin/NAME`, which
/// rc knows as /bin/NAME, as $path is Plan 9's `(. /bin)`; or an ELF file at
/// its path in the namespace, read whole and loaded from there. A file starting
/// `#!` runs as a kernel's exec runs one: its interpreter, an argument if the
/// line has one, the file, then the rest. A child that is rc (a script's
/// interpreter, or rc run by name) is given the boot image and the right to
/// make memory runnable, as this one was, to start its own; no other is.
///
/// Where 9front forks (a backquote, a subshell, a pipeline's earlier
/// stage, `&`, <{}), rc runs a copy of itself on a fork of this: its own
/// directory, and its namespace shared until it does `rfork n`, as a Plan 9
/// fork's are. Paths are resolved here against them, and FDIO given them
/// absolute (its directory and namespace are the process's).
final class AthanorSystem: RcSystem {
  /// What rc and its forks share: the boot image and the code of the
  /// programs started from it, and the streams numbered for <{} and >{}.
  final class Shared: @unchecked Sendable {
    let image: Handle
    let bootfs: Bootfs
    let lock = Lock()
    /// One copy of each program's code; used by one thread at a time.
    let code: SharedCode
    let loading = Lock()
    var numbered: [Int32: RcStream] = [:]
    var nextNumber: Int32 = 32
    init(image: consuming Handle) throws(Status) {
      bootfs = try Bootfs.map(image.raw, me: Process.own)
      code = try SharedCode(image: image.raw)
      self.image = image
    }
  }
  let shared: Shared
  /// This rc's directory and namespace.
  var cwd: String
  var namespace: Namespace?
  /// Whether it is in the note group rc was started in, whose notes come to
  /// what it starts (NoteQueue); not after `rfork s`.
  var grouped = true
  /// Whether it is rc's own, not a fork's; and for a fork the notes that
  /// had come when it was made.
  let own: Bool
  let noted: Int

  init(image: consuming Handle) throws(Status) {
    shared = try Shared(image: image)
    cwd = FDIO.currentDirectory
    namespace = FDIO.namespace
    own = true
    noted = 0
  }

  init(forking s: AthanorSystem) {
    shared = s.shared
    cwd = s.cwd
    namespace = s.namespace
    grouped = s.grouped
    own = false
    noted = NoteQueue.shared.count
  }

  /// A fork's: the same namespace (until it forks its own), its own
  /// directory.
  func fork() -> RcSystem { AthanorSystem(forking: self) }

  func bind(_ new: String, _ old: String, _ how: RcBind, create: Bool) -> String? {
    guard let namespace else { return "no namespace to bind in" }
    guard let from = full(new), let to = full(old) else { return "bad path" }
    let placement: Namespace.Placement = switch how {
    case .replace: .replace
    case .before: .before
    case .after: .after
    }
    do throws(NamespaceError) { try namespace.bind(from, at: to, placement, create: create) } catch {
      return error.text
    }
    return nil
  }

  /// `path` absolute against this directory, and cleaned.
  func full(_ path: String) -> String? {
    guard !path.isEmpty else { return nil }
    let abs = path.hasPrefix("/") ? path : (cwd == "/" ? "/" + path : cwd + "/" + path)
    guard let names = try? Namespace.clean(abs) else { return nil }
    return "/" + names.joined(separator: "/")
  }

  /// The node at `path`'s kind, if it's there: a path with mount points
  /// below it and nothing mounted there (/ itself) a directory, as the
  /// namespace lists it.
  func kind(_ path: String) -> NodeIPC.NodeKind? {
    guard let namespace, let p = full(path) else { return nil }
    if var c = try? namespace.open(p) { return (try? c.stat(fields: 0))?.qid.kind }
    return (try? namespace.list(p, fields: 0)) != nil ? .directory : nil
  }

  func open(_ path: String, _ mode: RcOpen) -> RcStream? {
    let flags: Int32
    switch mode {
    case .read: flags = OpenFlags.readOnly
    case .readWrite: flags = OpenFlags.readWrite
    case .write: flags = OpenFlags.writeOnly | OpenFlags.create | OpenFlags.truncate
    case .append: flags = OpenFlags.writeOnly | OpenFlags.create | OpenFlags.append
    }
    // /dev/fd/N: one of rc's own numbered streams (<{}), or a descriptor
    // rc was started with.
    if let n = FDIO.descriptorPath(path) {
      if let s = shared.lock.withLock({ shared.numbered[n] }) { return s }
      if n < 3 || td_stdio_has(n, nil) { return Standard(n) }
    }
    guard let p = full(path), case .success(let fd) = FDIO.open(p, flags: flags, in: namespace) else { return nil }
    return FileStream(fd, reads: mode == .read ? true : mode == .readWrite ? nil : false)
  }

  func pipe() -> (RcStream, RcStream) { PipeStream.pair() }

  /// A number for `s` (32 to 63, round again: below td_stdio.h's limit
  /// and above what a script names), its path /dev/fd/N.
  func descriptor(_ s: RcStream) -> (fd: Int32, path: String)? {
    let n = shared.lock.withLock { () -> Int32 in
      let n = shared.nextNumber
      shared.nextNumber = n == 63 ? 32 : n + 1
      shared.numbered[n] = s
      return n
    }
    return (n, "/dev/fd/\(n)")
  }

  /// Where a program's file is: in the boot image, by its name there, or in
  /// the namespace, by its path.
  enum Place {
    case image(String)
    case file(String)
    /// Its name, the last of its path.
    var name: String {
      let path = switch self { case .image(let p), .file(let p): p }
      return path.split(separator: "/").last.map { String($0) } ?? path
    }
  }
  static let elf: [UInt8] = [0x7F, 0x45, 0x4C, 0x46]

  /// The program at `path`, if there is one: an ELF file (one starting `#!`
  /// is a script, which `interpreter` reads), the boot image's first.
  func program(_ path: String) -> Place? {
    guard let p = full(path) else { return nil }
    let names = p.split(separator: "/")
    if names.count == 2, names[0] == "bin" {
      let name = "bin/" + String(names[1])
      if let file = shared.bootfs.find(name), file.length >= 4,
        shared.bootfs.bytes(offset: file.offset, length: 4) == Self.elf
      { return .image(name) }
    }
    guard let ns = namespace, var file = try? ns.open(p), let head = try? file.read(offset: 0, max: 4), head == Self.elf else {
      return nil
    }
    return .file(p)
  }

  /// The bytes of the program at `path`, in a Memory of rc's own, and how
  /// many they are.
  func contents(_ path: String) throws(Status) -> LoadedFile {
    guard let ns = namespace, var c = try? ns.open(path), let size = try? c.stat(fields: NodeIPC.Fields.all).size, size > 0 else {
      throw .invalid
    }
    let memory = try Memory.create(pages: (size + 4095) / 4096)
    let to = try Mapping(memory, length: size)
    var file = NodeFile(c)
    var at: UInt64 = 0
    while at < size {
      guard let bytes = try? file.read(offset: at, max: NodeFile.preferredIO), !bytes.isEmpty, UInt64(bytes.count) <= size - at else {
        throw .invalid
      }
      bytes.withUnsafeBytes { from in
        (to.address + Int(at)).copyMemory(from: from.baseAddress!, byteCount: from.count)
      }
      at += UInt64(bytes.count)
    }
    return LoadedFile(memory: memory, length: size)
  }

  /// A script's `#!` line: its interpreter and the argument after it, if
  /// any (the line's first 256 bytes, as Linux reads them).
  func interpreter(_ path: String) -> (path: String, argument: String?)? {
    guard let s = open(path, .read) else { return nil }
    defer { s.close() }
    guard let head = s.read(), head.starts(with: Array("#!".utf8)) else { return nil }
    let line = head.dropFirst(2).prefix(254).prefix { $0 != 0x0A }
    let words = line.split { $0 == 0x20 || $0 == 0x09 }.map { String(decoding: $0, as: UTF8.self) }
    guard let first = words.first else { return nil }
    return (first, words.count > 1 ? words.dropFirst().joined(separator: " ") : nil)
  }

  func executable(_ path: String) -> Bool {
    if program(path) != nil { return true }
    guard let i = interpreter(path) else { return false }
    return program(i.path) != nil
  }

  func start(_ path: String, _ argv: [String], fds: [Int32: RcStream], environment: [String]) -> RcJob? {
    if let p = program(path) { return start(program: p, argv, fds: fds) }
    guard let i = interpreter(path), let p = program(i.path) else { return nil }
    let args = [i.path] + (i.argument.map { [$0] } ?? []) + [path] + argv.dropFirst()
    return start(program: p, args, fds: fds)
  }

  /// The program `file` loaded into a new domain, not yet
  /// started; an rc may start programs too.
  func load(_ file: Place, starts: Bool) -> Spawned? {
    let authority: UInt64 = starts ? 3 : 1  // LOG, and MINT_EXEC
    return shared.loading.withLock {
      do throws(LoadFailure) {
        switch file {
        case .image(let name):
          return try Program.load(shared.bootfs, name, shared: shared.code, me: Process.own, sched: Process.sched,
                                  authority: authority, stackPages: 4)
        case .file(let path):
          let whole: LoadedFile
          do throws(Status) { whole = try contents(path) } catch {
            Log.warning("rc: can't read the whole of " + path)
            return nil
          }
          return try Program.load(copy: whole.memory, length: whole.length, path, shared.bootfs, shared: shared.code,
                                  me: Process.own, sched: Process.sched, authority: authority, stackPages: 4)
        }
      } catch {
        Log.warning("rc: can't load " + error.message)
        return nil
      }
    }
  }

  /// What a program of rc's is to be started with, or why not.
  func prepare(_ child: Spawned, _ argv: [String], starts: Bool, given: [(fd: Int32, stream: RcStream)],
               _ block: inout StartupBuilder) throws(Status) -> ChildStdio
  {
    block.args = argv
    // This copy of rc's directory: its forks have their own.
    block.directory = cwd
    // rc's namespace whole: each union's members in their order, those
    // marked for creating so marked, sealed if it is.
    if let ns = namespace {
      do throws(NamespaceError) { try block.mount(ns, in: child) } catch { Log.warning("rc: a mount isn't passed on: " + error.text) }
    }
    if starts {
      block.add(HandleType.bootfs, raw: try child.give(shared.image.raw, rights: (Rights.mapRead | Rights.grant).bits))
    }
    // Each of its descriptors, as many as a child takes: one it reads
    // if its stream is a source (or it is fd 0), one it writes if not.
    return try ChildStdio(for: child, in: &block,
                          descriptors: given.map { (fd: $0.fd, childReads: $0.stream.source ?? ($0.fd == 0)) })
  }

  /// Starts the program `file`. Only the boot image's rc may start programs.
  func start(program file: Place, _ argv: [String], fds: [Int32: RcStream]) -> RcJob? {
    let name = file.name
    var starts = false
    if case .image("bin/rc") = file { starts = true }
    // Its environment is rc's group, at the /env of rc's namespace (D81),
    // rc's variables written there already.
    let given = Rc.given(fds, below: Int32(TD_STDIO_FD_LIMIT), most: Int(TD_STDIO_FDS))
    guard let child = load(file, starts: starts) else { return nil }
    do throws(Status) {
      var block = StartupBuilder()
      let stdio = try prepare(child, argv, starts: starts, given: given, &block)
      let said = try ExitString(for: child, in: &block)
      // rc's own stdin on a terminal is lent before the program starts: what
      // is typed while it is loaded is its, not rc's.
      var lend: ChildStream? = nil
      if Terminal.current != nil, fds[0]?.standard == 0 { lend = stdio.stream(0) }
      if let lend { Terminal.current?.lend(lend) }
      do throws(Status) {
        try child.start(block)
      } catch {
        if let lend { Terminal.current?.reclaim(lend) }
        throw error
      }
      var relays: [Relay] = []
      for (fd, stream) in given {
        guard let ring = stdio.stream(fd) else { continue }
        // rc's own stdin on a terminal: lent already (no relay).
        if fd == 0, stream.standard == 0, Terminal.current != nil { continue }
        // A pipe is held for as long as the relay runs (rc drops its own hold
        // once the program is started); anything else is rc's.
        let pipe = stream.hold()
        let held = Unchecked((ring, stream, pipe))
        let relay: Relay?
        if ring.childReads {
          // Into the child: the stream, then the end (none for rc's own stdin).
          relay = try? Relay {
            let (ring, stream, pipe) = held.value
            defer { if pipe { stream.close() } }
            if stream.standard != 0 {
              while let bytes = stream.read() {
                if (try? ring.write(bytes)) == nil { return }
              }
            }
            try? ring.closeInput()
          }
        } else {
          // Out of it, into the stream, to its end; or until nobody reads the
          // stream, when the program is to find its reader gone.
          relay = try? Relay {
            let (ring, stream, pipe) = held.value
            defer { if pipe { stream.close() } }
            while let bytes = try? ring.read(), !bytes.isEmpty {
              if !stream.relay(bytes) { return ring.hangUp() }
            }
          }
        }
        if let relay {
          relays.append(relay)
        } else {
          if pipe { stream.close() }
          ring.hangUp()
        }
      }
      let job = Job(child, name: name, stdio: stdio, relays: relays, said: said)
      job.lent = lend
      if grouped { NoteQueue.shared.started(job) }
      return job
    } catch {
      // A domain with no thread ends only if it is ended.
      _ = sys(Call.domainKill, child.domain, 0)
      close(raw: child.domain)
      return nil
    }
  }

  func changeDirectory(_ path: String) -> Bool {
    guard kind(path) == .directory, let p = full(path) else { return false }
    cwd = p
    return true
  }

  var directory: String { cwd }

  /// The notes posted to rc (NoteQueue, D87).
  func takeNotes() -> [String] { NoteQueue.shared.take() }

  /// Whether a note came to its group since this fork was made, or, where
  /// rc runs a subshell itself, that it hasn't taken.
  var noteCame: Bool { grouped && NoteQueue.shared.came(since: own ? nil : noted) }

  /// rfork s: a note group of its own, which nothing posts to, since only
  /// the terminal of the group rc was started in posts notes.
  func forkNoteGroup() -> Bool {
    grouped = false
    if own { NoteQueue.shared.leave() }
    return true
  }

  /// rfork n, N and m: this rc's namespace (which its programs get) a
  /// clone of itself or a new empty one, sealed as before (Plan 9's
  /// noattach is inherited), then sealed if asked.
  func forkNamespace(clean: Bool, seal: Bool) -> Bool {
    guard let ns = namespace else { return false }
    let next: Namespace
    if clean {
      next = Namespace(sealed: ns.sealed)
    } else {
      guard let copy = try? ns.clone() else { return false }
      next = copy
    }
    if seal { next.seal() }
    namespace = next
    return true
  }

  /// /env's files (D81): none if rc was given no /env.
  func environmentFiles() -> [(name: String, bytes: [UInt8])]? {
    guard let ns = namespace, let entries = try? ns.list("/env") else { return [] }
    return entries.compactMap { e in
      guard var c = try? ns.open("/env/" + e.name), let bytes = try? c.readAll() else { return nil }
      return (e.name, bytes)
    }
  }

  func setEnvironmentFile(_ name: String, _ bytes: [UInt8]) { try? namespace?.setEnvironment(name, bytes) }

  /// rfork e and E: a new group from /svc/env's `new` (the launcher's,
  /// D81), mounted at /env, with e what the group held copied into it. The
  /// group is in rc's namespace, so this makes the namespace rc's own, as
  /// `rfork n` does.
  func forkEnvironment(clean: Bool) -> Bool {
    guard let ns = namespace, let next = try? ns.clone(), let group = try? ns.connect("/svc/env/new") else {
      return false
    }
    let copied = clean ? [] : environmentFiles() ?? []
    guard (try? next.mount(group, at: "/env")) != nil else { return false }
    for f in copied { try? next.setEnvironment(f.name, f.bytes) }
    namespace = next
    return true
  }

  /// A thread of rc's, joined by its job, its status what it returned.
  final class ThreadJob: RcJob, @unchecked Sendable {
    var thread: Relay? = nil
    let id = Numbers.next()
    var status = ""
    func wait() -> String {
      thread?.join()
      thread = nil
      return status
    }
  }

  func spawn(_ body: @escaping @Sendable () -> String) -> RcJob? {
    let job = ThreadJob()
    guard let thread = try? Relay({ job.status = body() }) else { return nil }
    job.thread = thread
    return job
  }

  /// Its domain's number, the one a trace names it by (cap_info).
  var processID: UInt64 { sys(Call.capInfo, Process.own).r3 }
  var nanoseconds: UInt64 { UInt64(truncatingIfNeeded: Clock.monotonic()) }

  // Attributes, through the fs service (M6j, `attr`): Node's stat lists
  // them; the Attributes calls (a file's and a directory's alike) change
  // them.
  func node(_ path: String) -> Handle? {
    guard let namespace, let p = full(path) else { return nil }
    return try? namespace.connect(p)
  }

  func attributes(_ path: String) -> [(name: String, value: AttributeText)]? {
    guard let ch = node(path) else { return nil }
    var n = NodeIPC.NodeClient(channel: ch)
    guard let st = try? n.stat(fields: NodeIPC.Fields.attributes) else { return nil }
    return st.attributes.map { a in
      func integer() -> Int64 { Int64(bitPattern: a.value.prefix(8).reversed().reduce(0) { $0 << 8 | UInt64($1) }) }
      switch a.kind {
      case 1, 9: return (a.name, .string(String(decoding: a.value, as: UTF8.self)))
      case 2 where a.value.count == 8: return (a.name, .int(integer()))
      case 6 where a.value.count == 1: return (a.name, .bool(a.value[0] != 0))
      case 5 where a.value.count == 8: return (a.name, .other("time " + String(integer())))
      default: return (a.name, .other("(\(a.value.count) bytes, kind \(a.kind))"))
      }
    }
  }

  func setAttribute(_ path: String, _ name: String, _ value: AttributeText?) -> Bool {
    guard let ch = node(path) else { return false }
    var f = FsIPC.FileClient(channel: ch)
    guard let value else { return (try? f.removeAttribute(name)) != nil }
    let attribute: FsIPC.Attribute
    switch value {
    case .int(let v):
      let u = UInt64(bitPattern: v)
      attribute = FsIPC.Attribute(name: name, kind: 2, value: (0..<8).map { UInt8(truncatingIfNeeded: u >> (8 * UInt64($0))) })
    case .bool(let b): attribute = FsIPC.Attribute(name: name, kind: 6, value: [b ? 1 : 0])
    case .string(let s), .other(let s): attribute = FsIPC.Attribute(name: name, kind: 1, value: Array(s.utf8))
    }
    return (try? f.setAttribute(attribute)) != nil
  }

  func list(_ directory: String) -> [String]? {
    guard let namespace, let p = full(directory), let entries = try? namespace.list(p, fields: 0) else { return nil }
    return entries.map { $0.name }
  }
}

/// The file of a program that isn't the boot image's.
struct LoadedFile: ~Copyable {
  let memory: Handle
  let length: UInt64
}

/// rc's notes (D87), as 9front's notifyf takes them: a note starting with
/// one of syssigname's is kept for rc as its trap's name (`interrupt` as
/// `sigint`), an interrupt only if none waits already; any other ends rc,
/// a note's default.
///
/// And the note group rc was started in, whose notes a cpu session's
/// terminal posts (`listen`): each is for rc, for its forks and for the
/// programs they started and wait for. A program can't be given a note, so
/// it ends as by the note's default. One started before rc has taken a
/// note ends too, since the note was for the command that started it.
final class NoteQueue: @unchecked Sendable {
  static let shared = NoteQueue()
  static let traps: [(note: String, trap: String)] = [
    ("hangup", "sighup"), ("interrupt", "sigint"), ("quit", "sigquit"), ("alarm", "sigalrm"), ("kill", "sigkill"),
    ("sys: fp: ", "sigfpe"), ("term", "sigterm"),
  ]
  let lock = Lock()
  var pending: [String] = []
  /// The programs a note ends, and how many notes the terminal has posted.
  var running: [Job] = []
  var posted = 0
  /// The terminal's last note that rc hasn't taken.
  var untaken: String? = nil
  /// Whether rc itself is in the group (not after its `rfork s`).
  var member = true

  /// From now on rc takes its notes.
  func start() {
    try? Note.notify { [self] note in
      guard let t = Self.traps.first(where: { note.hasPrefix($0.note) }) else { return false }
      lock.withLock { if t.trap != "sigint" || !pending.contains("sigint") { pending.append(t.trap) } }
      Terminal.current?.bump()  // rc waiting for a line on the console
      return true
    }
  }

  /// Reads the terminal's notes, on a thread, till it is gone: each read of
  /// dev/cpunote waits for one, and an empty one is the terminal's hangup.
  /// False if there is no such file.
  func listen(_ ns: Namespace) -> Bool {
    guard let file = try? ns.open("/mnt/term/dev/cpunote") else { return false }
    let raw = file.takeChannel().release()
    let thread = try? Thread.spawn { [self] in
      var notes = NodeIPC.NodeClient(channel: Handle(raw: raw))
      while let bytes = try? notes.read(offset: 0, max: 128) {
        guard !bytes.isEmpty else { return post("hangup") }
        post(String(decoding: bytes, as: UTF8.self))
      }
    }
    return thread != nil
  }

  /// `note` to the group.
  func post(_ note: String) {
    let trap = Self.traps.first { note.hasPrefix($0.note) }?.trap ?? note
    lock.withLock {
      posted += 1
      for job in running { end(job, note) }
      guard member else { return }
      untaken = note
      if trap != "sigint" || !pending.contains("sigint") { pending.append(trap) }
    }
    Terminal.current?.bump()
  }

  /// With the lock, which its `done` takes before its domain's handle goes.
  func end(_ job: Job, _ note: String) {
    guard sys(Call.domainKill, job.program.domain, Job.killed).status == 0, job.note == nil else { return }
    job.note = note
  }

  /// `job` runs, in the group.
  func started(_ job: Job) {
    lock.withLock {
      running.append(job)
      if let note = untaken { end(job, note) }
    }
  }

  /// `job` has ended: the note that did it, if one did.
  func done(_ job: Job) -> String? {
    lock.withLock {
      running.removeAll { $0 === job }
      return job.note
    }
  }

  /// rc itself leaves the group.
  func leave() {
    lock.withLock {
      member = false
      untaken = nil
    }
  }

  var count: Int { lock.withLock { posted } }
  func came(since count: Int?) -> Bool { lock.withLock { untaken != nil || (count ?? posted) != posted } }

  /// Whether notes wait to be taken.
  var waiting: Bool { lock.withLock { !pending.isEmpty } }

  func take() -> [String] {
    lock.withLock {
      defer { (pending, untaken) = ([], nil) }
      return pending
    }
  }
}
