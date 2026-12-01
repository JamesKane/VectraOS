// SPDX-License-Identifier: BSD-3-Clause

// The host's C library and Foundation, under one name for the host tools:
// Glibc and FoundationEssentials on Linux, Darwin and Foundation on the
// Mac. A call that must be qualified (a type's own `close` hides the C
// one) is written `HostSystem.close`.

#if canImport(Glibc)
@_exported import Glibc
#elseif canImport(Darwin)
@_exported import Darwin
#endif

#if canImport(FoundationEssentials)
@_exported import FoundationEssentials
#else
@_exported import Foundation
#endif

/// Starts `body` on a new thread and returns it, or nil if pthread_create
/// failed. Darwin's pthread_t is a pointer and its start routine's
/// argument isn't optional; glibc's is an integer, its argument optional.
/// `stackSize` (bytes) is the thread's stack, if not 0.
public func startThread(stackSize: Int = 0, _ body: @escaping @Sendable () -> Void) -> pthread_t? {
  final class Box {
    let body: @Sendable () -> Void
    init(_ body: @escaping @Sendable () -> Void) { self.body = body }
  }
  let box = Unmanaged.passRetained(Box(body)).toOpaque()
  var attributes = pthread_attr_t()
  pthread_attr_init(&attributes)
  defer { pthread_attr_destroy(&attributes) }
  if stackSize > 0 { pthread_attr_setstacksize(&attributes, stackSize) }
  #if canImport(Darwin)
  var thread: pthread_t?
  let r = pthread_create(&thread, &attributes, { p in
    Unmanaged<Box>.fromOpaque(p).takeRetainedValue().body()
    return nil
  }, box)
  #else
  var thread = pthread_t()
  let r = pthread_create(&thread, &attributes, { p in
    Unmanaged<Box>.fromOpaque(p!).takeRetainedValue().body()
    return nil
  }, box)
  #endif
  guard r == 0 else {
    Unmanaged<Box>.fromOpaque(box).release()
    return nil
  }
  return thread
}

#if canImport(Darwin)
/// glibc's names for stat's times, which Darwin calls `st_*timespec`.
extension stat {
  public var st_atim: timespec { st_atimespec }
  public var st_mtim: timespec { st_mtimespec }
  public var st_ctim: timespec { st_ctimespec }
}
#endif

#if canImport(Glibc)
/// SOCK_STREAM as the Int32 socket() takes (glibc imports it as an enum).
public let streamSocket = Int32(SOCK_STREAM.rawValue)
/// send()'s flag that makes a closed peer EPIPE, not SIGPIPE. Darwin has
/// none: openSocket sets it on the socket instead.
public let sendNoSignal = Int32(MSG_NOSIGNAL)
#else
public let streamSocket = SOCK_STREAM
public let sendNoSignal: Int32 = 0
#endif

/// A socket closed on exec, whose sends to a closed peer fail with EPIPE
/// rather than raising SIGPIPE.
public func openSocket(_ family: Int32, _ type: Int32, _ proto: Int32) -> Int32 {
  #if canImport(Glibc)
  return socket(family, type | Int32(SOCK_CLOEXEC.rawValue), proto)
  #else
  let fd = socket(family, type, proto)
  guard fd >= 0 else { return fd }
  _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
  var on: Int32 = 1
  _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
  return fd
  #endif
}

/// Empty file actions for posix_spawn_file_actions_init: glibc's are a
/// struct, Darwin's a pointer the calls take as optional.
#if canImport(Darwin)
public func spawnFileActions() -> posix_spawn_file_actions_t? { nil }
#else
public func spawnFileActions() -> posix_spawn_file_actions_t { posix_spawn_file_actions_t() }
#endif

/// Empty attributes for posix_spawnattr_init, likewise.
#if canImport(Darwin)
public func spawnAttributes() -> posix_spawnattr_t? { nil }
#else
public func spawnAttributes() -> posix_spawnattr_t { posix_spawnattr_t() }
#endif

/// Runs `command` under /bin/sh and returns its exit status (-1 if it
/// couldn't start or was killed). `system` is unavailable to Swift on the
/// Mac, and the tests that compile or call a tool need one name for both.
public func shell(_ command: String) -> Int32 {
  var argv: [UnsafeMutablePointer<CChar>?] = ["sh", "-c", command].map { strdup($0) } + [nil]
  defer { for p in argv { free(p) } }
  var pid: pid_t = 0
  guard posix_spawn(&pid, "/bin/sh", nil, nil, &argv, environ) == 0 else { return -1 }
  var status: Int32 = 0
  while waitpid(pid, &status, 0) < 0 {
    if errno != EINTR { return -1 }
  }
  // WIFEXITED and WEXITSTATUS are macros Swift doesn't import.
  return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
}

private final class StackRun<V>: @unchecked Sendable {
  var body: (() -> V)?
  var result: V?
}

/// Runs `body` on a thread with a `bytes`-byte stack and returns its result.
/// Swift Testing runs a test on a pooled thread, which has 512 KiB on the Mac
/// and 8 MiB on Linux: a test that recurses to a limit runs its deepest
/// code here.
public func withStack<T>(_ bytes: Int, _ body: @escaping () -> T) -> T {
  let run = StackRun<T>()
  run.body = body
  guard let thread = startThread(stackSize: bytes, { run.result = run.body?() }) else { return body() }
  pthread_join(thread, nil)
  return run.result!
}

private nonisolated(unsafe) let spawnLock: UnsafeMutablePointer<pthread_mutex_t> = {
  let p = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
  pthread_mutex_init(p, nil)
  return p
}()

/// Runs `command` under /bin/sh as popen(command, "r") does, and returns what
/// it wrote to standard output: the child is spawned directly (same process
/// group, standard input and error inherited), its output a pipe read to the
/// end. popen is unavailable to Swift on the Mac. A Foundation Process isn't
/// the same: a daemon the command starts (tmux's server) didn't survive it
/// on Linux.
public func shellOutput(_ command: String) -> String {
  // From the pipe's making to the write end's close, no other thread spawns:
  // a child that inherited this pipe's write end would hold the read open.
  pthread_mutex_lock(spawnLock)
  var fds: [Int32] = [0, 0]
  guard pipe(&fds) == 0 else {
    pthread_mutex_unlock(spawnLock)
    return ""
  }
  // Close-on-exec, so that another thread's child doesn't inherit these (the
  // read would then not end while that child lives); dup2 clears it on fd 1.
  for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
  var actions = spawnFileActions()
  posix_spawn_file_actions_init(&actions)
  defer { posix_spawn_file_actions_destroy(&actions) }
  posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
  posix_spawn_file_actions_addclose(&actions, fds[0])
  posix_spawn_file_actions_addclose(&actions, fds[1])
  var argv: [UnsafeMutablePointer<CChar>?] = ["sh", "-c", command].map { strdup($0) } + [nil]
  defer { for p in argv { free(p) } }
  var pid: pid_t = 0
  let started = posix_spawn(&pid, "/bin/sh", &actions, nil, &argv, environ) == 0
  close(fds[1])
  pthread_mutex_unlock(spawnLock)
  var out: [UInt8] = []
  if started {
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
      let n = read(fds[0], &buffer, buffer.count)
      if n < 0 && errno == EINTR { continue }
      if n <= 0 { break }
      out += buffer[0..<n]
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
  }
  close(fds[0])
  return String(decoding: out, as: UTF8.self)
}
