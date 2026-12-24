// SPDX-License-Identifier: BSD-3-Clause

// posix_spawn, posix_spawnp and waitpid (POSIX XSH, <spawn.h> and
// <sys/wait.h>): a program started as a process of its own (no fork), found
// and loaded as rc's are (Programs.swift). Only a program that may start
// others can: one whose manifest says `programs`, which gives it the boot
// image and the right to make memory runnable; in any other posix_spawn is
// EPERM before it does anything. The child is given the caller's namespace
// whole, so its /env (D81) and files are the caller's, and starts in the
// caller's current directory. It may start no programs itself, and is given
// no descriptors: its stdin is empty and its stdout and stderr go to the
// log, as for any process given none (td_stdio.h). A child's pid is its
// domain's number, and its handle waits here until waitpid.

import Loader
import Node
import Sys

/// The children started and not yet waited for: pid, domain.
nonisolated(unsafe) var children: [(pid: Int32, domain: Spawned)] = []
let childrenLock = Lock()

/// What it starts them with, from the first posix_spawn on: the boot
/// image, taken from its startup then.
nonisolated(unsafe) var spawnPrograms: Programs? = nil
let spawnLock = Lock()

/// The programs this process may start; nil if it may start none.
func startable() -> Programs? {
  spawnLock.withLock {
    if let p = unsafe spawnPrograms { return p }
    // The right first: a boot image given for another use isn't taken.
    guard Programs.allowed, let image = Startup.current.take(HandleType.bootfs) else { return nil }
    unsafe spawnPrograms = try? Programs(image: image)
    return unsafe spawnPrograms
  }
}

/// argv's strings, up to its null.
func strings(_ list: UnsafePointer<UnsafeMutablePointer<CChar>?>?) -> [String] {
  guard let list = unsafe list else { return [] }
  var out: [String] = []
  var i = 0
  while let s = unsafe list[i] {
    out.append(unsafe String(cString: s))
    i += 1
  }
  return out
}

/// Starts the program at `path` with `args`: its pid, or the error.
func spawn(_ programs: Programs, _ path: String, _ args: [String]) -> Result<Int32, Errno> {
  guard !path.isEmpty else { return .failure(Errno.noEntry) }
  let ns: Namespace, absolute: String
  switch FDIO.resolve(path) {
  case .failure(let e): return .failure(e)
  case .success(let found): (ns, absolute) = found
  }
  let found: Programs.Place?
  do throws(LoadFailure) { found = try programs.find(absolute, in: ns) } catch {
    return .failure(error.status == .noMemory ? Errno(12) : Errno.io)  // ENOMEM: it can't tell what is there
  }
  guard let place = found else {
    // There, but no ELF file: a directory, a script.
    if (try? ns.open(absolute)) != nil { return .failure(Errno(8)) }  // ENOEXEC
    return .failure(FDIO.missing(ns, absolute))
  }
  let child: Spawned
  do throws(LoadFailure) { child = try programs.load(place, in: ns) } catch {
    return .failure(Errno(error.status == .noMemory ? 12 : 8))  // ENOMEM, or ENOEXEC: not a program it could start
  }
  /// Whether the child is this call's to let go, not a waiter's.
  var mine = true
  do {
    var block = StartupBuilder()
    block.args = args.isEmpty ? [place.name] : args
    block.directory = FDIO.currentDirectory
    try block.mount(ns, in: child)
    let info = sys(Call.capInfo, child.domain)
    try info.check()
    let pid = Int32(truncatingIfNeeded: info.r3)
    // Listed first: a child that ends at once is there to be waited for.
    childrenLock.withLock { unsafe children.append((pid, child)) }
    do throws(Status) { try child.start(block) } catch {
      // Unless a waitpid(-1) has it already, which then sees it end.
      mine = childrenLock.withLock {
        guard let i = unsafe children.firstIndex(where: { $0.pid == pid }) else { return false }
        _ = unsafe children.remove(at: i)
        return true
      }
      throw error
    }
    return .success(pid)
  } catch {
    // A domain with no thread ends only if it is ended.
    _ = sys(Call.domainKill, child.domain, 0)
    if mine { _ = sys(Call.capClose, child.domain) }
    return .failure(Errno(12))
  }
}

/// posix_spawn: the program at `path`, given `argv`; `envp` is the
/// environment the child would have, which is its /env, the caller's
/// (D81), so it isn't read. File actions and attributes aren't taken
/// (ENOSYS for any). The error, or 0 with the pid in `pid`.
@c(posix_spawn) public func fdioPosixSpawn(
  _ pid: UnsafeMutablePointer<Int32>?, _ path: UnsafePointer<CChar>?, _ actions: UnsafeRawPointer?,
  _ attributes: UnsafeRawPointer?, _ argv: UnsafePointer<UnsafeMutablePointer<CChar>?>?,
  _ envp: UnsafePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32 {
  guard let programs = startable() else { return 1 }  // EPERM
  guard unsafe actions == nil, unsafe attributes == nil else { return 38 }  // ENOSYS
  guard let path = unsafe path else { return Errno.invalid.code }
  switch spawn(programs, unsafe String(cString: path), unsafe strings(argv)) {
  case .success(let p):
    if let pid = unsafe pid { unsafe pid.pointee = p }
    return 0
  case .failure(let e): return e.code
  }
}

/// posix_spawnp: posix_spawn, a name without a slash looked for in /bin
/// (there is no PATH).
@c(posix_spawnp) public func fdioPosixSpawnp(
  _ pid: UnsafeMutablePointer<Int32>?, _ file: UnsafePointer<CChar>?, _ actions: UnsafeRawPointer?,
  _ attributes: UnsafeRawPointer?, _ argv: UnsafePointer<UnsafeMutablePointer<CChar>?>?,
  _ envp: UnsafePointer<UnsafeMutablePointer<CChar>?>?
) -> Int32 {
  guard let file = unsafe file else { return Errno.invalid.code }
  let name = unsafe String(cString: file)
  let path = name.isEmpty || name.utf8.contains(0x2F) ? name : "/bin/" + name
  return unsafe path.withCString { unsafe fdioPosixSpawn(pid, $0, actions, attributes, argv, envp) }
}

@c(posix_spawn_file_actions_init) public func fdioActionsInit(_ a: UnsafeMutableRawPointer?) -> Int32 { 0 }
@c(posix_spawn_file_actions_destroy) public func fdioActionsDestroy(_ a: UnsafeMutableRawPointer?) -> Int32 { 0 }
@c(posix_spawnattr_init) public func fdioAttrInit(_ a: UnsafeMutableRawPointer?) -> Int32 { 0 }
@c(posix_spawnattr_destroy) public func fdioAttrDestroy(_ a: UnsafeMutableRawPointer?) -> Int32 { 0 }

/// The exit code waitpid gives a domain's: its low byte, as POSIX's, but
/// for one the kernel ended, whose code has a low byte of 0 or of an
/// address: 137 killed and 139 faulted, as a shell gives a program SIGKILL
/// or SIGSEGV ended.
func exitStatus(_ code: UInt64) -> Int32 {
  switch code >> 48 {
  case 0xdead: 137
  case 0xfa17: 139
  default: Int32(code & 0xFF)
  }
}

/// waitpid: waits for the child `pid` (or, for -1, the first one
/// started still waiting) to end, unless WNOHANG (1) and it hasn't (0);
/// its status as Linux encodes an exit, and the child is let go. ECHILD
/// for no such child, one another thread is waiting for among them.
@c(waitpid) public func fdioWaitpid(_ pid: Int32, _ status: UnsafeMutablePointer<Int32>?, _ options: Int32) -> Int32 {
  // The one that waits for it takes it out of the list, so its handle is
  // closed once; with WNOHANG only if it has ended.
  var running = false
  let taken = childrenLock.withLock { () -> (pid: Int32, domain: Spawned)? in
    guard let i = unsafe children.firstIndex(where: { pid == -1 || $0.pid == pid }) else { return nil }
    if options & 1 != 0 {
      let info = sys(Call.domainInfo, unsafe children[i].domain.domain)
      if info.status == 0, info.r1 != 2 {
        running = true
        return nil
      }
    }
    return unsafe children.remove(at: i)
  }
  if running { return 0 }
  guard let taken else {
    errno = 10  // ECHILD
    return -1
  }
  let code = taken.domain.exitCode()
  _ = sys(Call.capClose, taken.domain.domain)
  if let status = unsafe status { unsafe status.pointee = exitStatus(code) << 8 }
  return taken.pid
}
