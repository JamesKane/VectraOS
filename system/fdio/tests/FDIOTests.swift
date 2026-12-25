// SPDX-License-Identifier: BSD-3-Clause

// fdio over a NodeTree (V2): what it does through Node alone, which is
// how tier 1 reaches services' trees (/svc) until the fs service comes
// with Taisce (V3), when todhchai's comparison with Linux over a volume
// comes too. Files a box allows to be made, a service's text leaves,
// directories, the current directory and paths, a walk, and errno as
// Linux sets it; what needs the fs protocol (truncating, renaming) fails
// as it must on a node that doesn't speak it.

import FDIO
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import IPC
import Node
import HostSystem
import Testing

/// A tree on its own dispatcher thread, mounted at /svc/t in the
/// namespace fdio resolves in (FDIO.install).
final class Rig: @unchecked Sendable {
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  var thread: pthread_t?

  init() throws {
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { "running\n" })
    tree.file("data/hello", Array("hello, world".utf8))
    tree.directory("box", allowsCreate: true, maxClientFile: 4 << 20)
    tree.directory("box/inner", allowsCreate: true)
    thread = startThread {
      let r = self
      try? r.dispatcher.run()
    }
    let ends = try Channel.create()
    try tree.serve(ends.b)
    let ns = Namespace()
    try ns.mount(ends.a, at: "/svc/t", create: true)
    FDIO.install(ns)
    _ = FDIO.changeDirectory("/")
  }

  func stop() {
    dispatcher.stop()
    if let thread { pthread_join(thread, nil) }
    dispatcher.removeAll()
  }
}

func value<T>(_ r: Result<T, Errno>) -> T? { if case .success(let v) = r { v } else { nil } }
func failure<T>(_ r: Result<T, Errno>) -> Errno? { if case .failure(let e) = r { e } else { nil } }

func read(_ fd: Int32, _ count: Int, at offset: Int64? = nil) -> [UInt8]? {
  var buffer = [UInt8](repeating: 0, count: count)
  let n = buffer.withUnsafeMutableBytes { value(FDIO.read(fd, into: $0, at: offset)) }
  return n.map { Array(buffer[..<$0]) }
}

func write(_ fd: Int32, _ bytes: [UInt8], at offset: Int64? = nil) -> Int? {
  bytes.withUnsafeBytes { value(FDIO.write(fd, $0, at: offset)) }
}

/// One rig at a time: fdio's namespace and descriptors are the process's.
@Suite(.serialized)
struct FDIOTests {
  @Test func filesAreMadeWrittenSoughtAndRead() throws {
    let rig = try Rig()
    defer { rig.stop() }
    let path = "/svc/t/box/notes"
    let fd = try #require(value(FDIO.open(path, flags: OpenFlags.readWrite | OpenFlags.create)))
    #expect(write(fd, Array("one two three".utf8)) == 13)
    #expect(value(FDIO.seek(fd, 4, whence: SEEK_SET)) == 4)
    #expect(read(fd, 3) == Array("two".utf8))
    #expect(value(FDIO.seek(fd, -5, whence: SEEK_END)) == 8)
    #expect(read(fd, 100) == Array("three".utf8))
    #expect(read(fd, 100) == [])  // the end
    #expect(write(fd, Array("TWO".utf8), at: 4) == 3)
    #expect(read(fd, 7, at: 0) == Array("one TWO".utf8))
    #expect(value(FDIO.status(fd))?.size == 13)
    #expect(value(FDIO.close(fd)) != nil)
    #expect(failure(FDIO.close(fd)) == Errno.badDescriptor)
    // O_APPEND writes at the end; O_EXCL refuses what's there.
    let appending = try #require(value(FDIO.open(path, flags: OpenFlags.writeOnly | OpenFlags.append)))
    #expect(write(appending, Array("!".utf8)) == 1)
    _ = FDIO.close(appending)
    #expect(value(FDIO.status(path))?.size == 14)
    #expect(failure(FDIO.open(path, flags: OpenFlags.writeOnly | OpenFlags.create | OpenFlags.exclusive))
              == Errno.exists)
  }

  /// A megabyte written and read back through a descriptor: on the
  /// file's ring once it moves bulk (D103), its writes behind seen by the
  /// stat, the seek and the reads after them, and done by close.
  @Test func aMegabyteGoesThroughTheRing() throws {
    let rig = try Rig()
    defer { rig.stop() }
    let path = "/svc/t/box/big"
    let bytes = (0..<(1 << 20) + 3001).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 13) }
    let fd = try #require(value(FDIO.open(path, flags: OpenFlags.readWrite | OpenFlags.create)))
    var at = 0
    while at < bytes.count {
      let n = Swift.min(65536, bytes.count - at)
      #expect(write(fd, Array(bytes[at..<at + n])) == n)
      at += n
    }
    #expect(value(FDIO.status(fd))?.size == UInt64(bytes.count))
    #expect(value(FDIO.seek(fd, 0, whence: SEEK_SET)) == 0)
    var back: [UInt8] = []
    while let b = read(fd, 8192), !b.isEmpty { back += b }
    #expect(back == bytes)
    #expect(read(fd, 100, at: 1_000_000) == Array(bytes[1_000_000..<1_000_100]))
    #expect(value(FDIO.close(fd)) != nil)
  }

  @Test func servicesLeavesReadAsFiles() throws {
    let rig = try Rig()
    defer { rig.stop() }
    let fd = try #require(value(FDIO.open("/svc/t/status", flags: OpenFlags.readOnly)))
    #expect(read(fd, 100) == Array("running\n".utf8))
    _ = FDIO.close(fd)
    let hello = try #require(value(FDIO.open("/svc/t/data/hello", flags: OpenFlags.readOnly)))
    #expect(read(hello, 5, at: 7) == Array("world".utf8))
    _ = FDIO.close(hello)
  }

  /// Whole files, for programs that move one at a time.
  @Test func wholeFilesAndNames() throws {
    let rig = try Rig()
    defer { rig.stop() }
    let bytes = (0..<200_003).map { UInt8(truncatingIfNeeded: $0 &* 13) }
    try FDIO.write("/svc/t/box/whole", bytes)
    let back = try FDIO.contents("/svc/t/box/whole")
    #expect(back == bytes)
    try FDIO.write("/svc/t/box/whole", [1, 2], append: true)
    let more = try FDIO.contents("/svc/t/box/whole")
    #expect(more == bytes + [1, 2])
    try FDIO.tell("/svc/t/box/whole", [9])
    let told = try FDIO.contents("/svc/t/box/whole")
    #expect(told.count == bytes.count + 2 && told.first == 9)
    try FDIO.write("/svc/t/box/whole", [3])
    let again = try FDIO.contents("/svc/t/box/whole")
    #expect(again == [3])
    let names = try FDIO.names(in: "/svc/t/box")
    #expect(names.sorted() == ["inner", "whole"])
    #expect(FDIO.isDirectory("/svc/t/box") && !FDIO.isDirectory("/svc/t/status"))
    #expect(FDIO.exists("/svc/t/status") && !FDIO.exists("/svc/t/none"))
    // Nothing serves /svc: it is there for what is mounted below it.
    let above = try FDIO.names(in: "/svc")
    #expect(above == ["t"] && FDIO.isDirectory("/svc") && !FDIO.exists("/sv"))
    #expect(throws: Errno.noEntry) { try FDIO.contents("/svc/t/none") }
    #expect(throws: Errno.noEntry) { try FDIO.tell("/svc/t/none", [1]) }
  }

  @Test func errorsAreLinuxs() throws {
    let rig = try Rig()
    defer { rig.stop() }
    #expect(failure(FDIO.open("/svc/t/nope", flags: OpenFlags.readOnly)) == Errno.noEntry)
    #expect(failure(FDIO.open("/svc/t/box", flags: OpenFlags.writeOnly)) == Errno.isDirectory)
    #expect(failure(FDIO.open("/svc/t/status", flags: OpenFlags.readOnly | OpenFlags.directory)) == Errno.notDirectory)
    #expect(failure(FDIO.open("/svc/t/box/x", flags: OpenFlags.accessMode)) == Errno.invalid)
    #expect(failure(FDIO.open("/svc/t/missing/x", flags: OpenFlags.writeOnly | OpenFlags.create)) == Errno.noEntry)
    #expect(failure(FDIO.status("/elsewhere")) == Errno.noEntry)
    // A server that speaks only Node resizes by its wstat.
    let fd = try #require(value(FDIO.open("/svc/t/box/f", flags: OpenFlags.readWrite | OpenFlags.create)))
    #expect(write(fd, [1, 2, 3]) == 3)
    #expect(value(FDIO.truncate(fd, to: 1)) != nil)
    #expect(value(FDIO.status(fd))?.size == 1)
    _ = FDIO.close(fd)
  }

  /// Why a path isn't there: ENOTDIR where a name before its last is a file, however far up, and else ENOENT.
  @Test func aMissingPathSaysWhy() throws {
    let rig = try Rig()
    defer { rig.stop() }
    let fd = try #require(value(FDIO.open("/svc/t/box/inner/f", flags: OpenFlags.writeOnly | OpenFlags.create)))
    _ = FDIO.close(fd)
    let make = OpenFlags.writeOnly | OpenFlags.create
    for (path, why) in [
      ("/svc/t/box/inner/none", Errno.noEntry), ("/svc/t/box/none/x", Errno.noEntry), ("/svc/t/box/none/x/y/z", Errno.noEntry),
      ("/svc/t/box/inner/f/x", Errno.notDirectory), ("/svc/t/box/inner/f/x/y/z", Errno.notDirectory), ("/svc/t/status/x", Errno.notDirectory),
      ("/svc/none", Errno.noEntry), ("/svc/none/x", Errno.noEntry), ("/none", Errno.noEntry), ("/none/x/y", Errno.noEntry),
    ] {
      #expect(failure(FDIO.open(path, flags: OpenFlags.readOnly)) == why, "open \(path)")
      #expect(failure(FDIO.status(path)) == why, "stat \(path)")
      #expect(failure(FDIO.rename(path, to: "/svc/t/box/to")) == why, "rename \(path)")
    }
    for (path, why) in [
      ("/svc/t/box/none/x", Errno.noEntry), ("/svc/t/box/none/x/y", Errno.noEntry), ("/svc/t/box/inner/f/x", Errno.notDirectory),
      ("/svc/t/box/inner/f/x/y", Errno.notDirectory),
    ] {
      #expect(failure(FDIO.open(path, flags: make)) == why, "create \(path)")
      #expect(failure(FDIO.makeDirectory(path)) == why, "mkdir \(path)")
      #expect(failure(FDIO.rename("/svc/t/box/inner/f", to: path)) == why, "rename to \(path)")
    }
    #expect(FDIO.exists("/svc/t/box/inner/f"))
    // A path that ends in "/" is a directory's.
    #expect(failure(FDIO.status("/svc/t/box/inner/f/")) == Errno.notDirectory)
    #expect(value(FDIO.status("/svc/t/box/inner/"))?.isDirectory == true && value(FDIO.status("/"))?.isDirectory == true)
  }

  @Test func directoriesAndPaths() throws {
    let rig = try Rig()
    defer { rig.stop() }
    #expect(value(FDIO.makeDirectory("/svc/t/box/made")) != nil)
    #expect(failure(FDIO.makeDirectory("/svc/t/box/made")) == Errno.exists)
    #expect(value(FDIO.status("/svc/t/box/made"))?.isDirectory == true)
    // The current directory: relative paths, getcwd and realpath.
    #expect(value(FDIO.changeDirectory("/svc/t/box")) != nil)
    #expect(FDIO.currentDirectory == "/svc/t/box")
    let fd = try #require(value(FDIO.open("made/file", flags: OpenFlags.writeOnly | OpenFlags.create)))
    _ = FDIO.close(fd)
    #expect(value(FDIO.realPath("made/../made/./file")) == "/svc/t/box/made/file")
    #expect(failure(FDIO.changeDirectory("made/file")) == Errno.notDirectory)
    let listing = try #require(value(FDIO.openDirectory(".")))
    var names: [String] = []
    while let e = listing.read() {
      if e.name != "." && e.name != ".." { names.append(e.name) }
    }
    #expect(names.sorted() == ["inner", "made"])
    #expect(failure(FDIO.removeDirectory("made")) == Errno.notEmpty)
    #expect(value(FDIO.unlink("made/file")) != nil)
    #expect(value(FDIO.removeDirectory("made")) != nil)
    #expect(failure(FDIO.status("made")) == Errno.noEntry)
  }

  @Test func aWalkVisitsEveryNode() throws {
    let rig = try Rig()
    defer { rig.stop() }
    for p in ["/svc/t/box/a", "/svc/t/box/inner/b"] {
      let fd = try #require(value(FDIO.open(p, flags: OpenFlags.writeOnly | OpenFlags.create)))
      _ = FDIO.close(fd)
    }
    let walk = Walk(["/svc/t/box"], order: { $0.name < $1.name })
    let fd = try #require(value(FDIO.open("/svc/t/box/a", flags: OpenFlags.writeOnly)))
    _ = Array("four".utf8).withUnsafeBytes { FDIO.write(fd, $0) }
    _ = FDIO.close(fd)
    var seen: [String] = []
    while let e = walk.next() {
      seen.append("\(e.info) \(e.path)")
      // Each status, from its directory's listing, is stat's.
      #expect(e.status == value(FDIO.status(e.path)))
    }
    #expect(seen == ["directory /svc/t/box", "file /svc/t/box/a", "directory /svc/t/box/inner",
                     "file /svc/t/box/inner/b", "directoryAfter /svc/t/box/inner", "directoryAfter /svc/t/box"])
    #expect(value(FDIO.status("/svc/t/box/a"))?.size == 4)
  }
}
