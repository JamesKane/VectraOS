// [BM] ringtest: Node's bulk ring (D67, D103) in one program: a NodeTree served over a real endpoint on a thread, and a client of it that attaches
// ring pairs, reads and writes through them, and checks the bytes, what a bad pair or a bad entry is answered, and that a pair goes with its
// session. D103's checks: a file's first full read is a message and its second attaches; a server that refuses keeps it on messages; a write's
// error comes back at the next write or at finish; a read after writes sees them; reads ahead stop at the file's end. And FDIO's: a long file read
// and written through descriptors, whole.
import FDIO
import IPC
import Node
import Ring
import Sys

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failedChecks = 0
func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failedChecks += 1; Log.write("athanor: ringtest: FAILED \(name)\n") }
}

/// `count` bytes of a pattern that differs from offset to offset.
func pattern(_ count: Int, seed: UInt8 = 0) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: count)
    var i = 0
    while i < count { out[i] = UInt8(truncatingIfNeeded: i &* 7 &+ (i >> 9)) &+ seed; i += 1 }
    return out
}

func text(_ s: String) -> [UInt8] { Array(s.utf8) }

/// The served tree. The dispatcher's thread alone touches `disk`.
final class World: @unchecked Sendable {
    let dispatcher: IPCDispatcher
    let tree: NodeTree
    static let imageSize = 1_000_003
    static let diskSize = 300_000
    var disk = pattern(diskSize)

    init() throws(Status) {
        dispatcher = try IPCDispatcher()
        tree = NodeTree(dispatcher: dispatcher, rootAllowsCreate: true)               // FDIO's whole-file write makes its file
        tree.text("status", read: { "ring status: ok\n" })
        tree.device("image", size: { UInt64(World.imageSize) }, read: { offset, count in
            let at = Int(offset)
            guard at < World.imageSize else { return [] }
            let n = min(count, World.imageSize - at)
            var out = [UInt8](repeating: 0, count: n)
            var i = 0
            while i < n { out[i] = UInt8(truncatingIfNeeded: (at + i) &* 7 &+ ((at + i) >> 9)); i += 1 }
            return out
        })
        tree.device("disk", size: { UInt64(World.diskSize) }, read: { [self] offset, count in
            let at = Int(offset)
            return at >= disk.count ? [] : Array(disk[at..<min(disk.count, at + count)])
        }, write: { [self] (offset: UInt64, data: [UInt8]) throws(NodeError) in
            guard Int(offset) + data.count <= disk.count else { throw .io }
            var i = 0
            while i < data.count { disk[Int(offset) + i] = data[i]; i += 1 }
        })
        tree.file("out", [], writable: true)
        tree.stream("feed", NodeStream(take: { max in [UInt8](repeating: 7, count: max) }))
        tree.directory("dir")
    }
}

/// What a failed call said, as its NodeError (nil: it didn't fail that way).
func remote<R: ~Copyable>(_ body: () throws(IPCError<NodeIPC.NodeError>) -> R) -> NodeIPC.NodeError? {
    do { _ = try body() } catch { if case .remote(let e) = error { return e } }
    return nil
}

/// What a server says to a pair of `slots` in `pages` of memory, its rings unmade unless `made`: its error (nil: it took it).
func refused(_ target: inout NodeIPC.NodeClient, pages: UInt64, slots: UInt32 = 4, dataOffset: UInt64 = 8192, dataSize: UInt64 = 4096, made: Bool = true,
             resizable: Bool = false) throws(Status) -> NodeIPC.NodeError? {
    let memory: Handle
    if resizable {
        let r = sys(Call.memCreate, pages, 4, 16)
        guard r.status == 0 else { throw Status.invalid }
        memory = Handle(raw: r.r1)
    } else {
        memory = try Memory.create(pages: pages)
    }
    if made {
        let mapping = try Mapping(memory, length: 8192)
        _ = unsafe NativeRing.create(mapping.address, size: 4096, slotSize: NodeBulk.sqEntry, count: 4, format: NodeBulk.sqFormat)
        _ = unsafe NativeRing.create(mapping.address + 4096, size: 4096, slotSize: NodeBulk.cqEntry, count: 4, format: NodeBulk.cqFormat)
    }
    let mine = try Signal.create()
    let bulk = NodeIPC.Bulk(memory: memory, serverBell: try Signal.create(), clientBell: try Doorbell.create(signal: mine, ring: 1, gone: 2),
                            sqSlots: slots, cqSlots: slots, cqOffset: 4096, dataOffset: dataOffset, dataSize: dataSize)
    do throws(IPCError<NodeIPC.NodeError>) { try target.attach(bulk) } catch { if case .remote(let e) = error { return e } }
    return nil
}

/// Everything `file` reads from 0, `size` bytes a read.
func readEverything(_ file: inout NodeFile, size: Int) throws(NodeFile.Failure) -> [UInt8] {
    var out: [UInt8] = []
    while true {
        let b = try file.read(offset: UInt64(out.count), max: size)
        if b.isEmpty { return out }
        out += b
    }
}

func run() throws {
    let world = try World()
    let endpoint = try Endpoint.create()
    let cap = try endpoint.duplicate(Rights.call | Rights.grant)
    let mounted = try endpoint.duplicate(Rights.call | Rights.grant)
    let fdio = try endpoint.duplicate(Rights.call | Rights.grant)
    try world.tree.serve(endpoint)
    _ = try Thread.spawn { world.dispatcher.run() }.release()
    var root = NodeIPC.NodeClient(channel: cap)
    let image = pattern(World.imageSize)
    _ = try root.stat()                                                                  // attached: what the dispatcher has from here on is counted
    // The first node opened has the dispatcher make the endpoint its connections share, which it keeps.
    let atRest = world.dispatcher.count + 1
    /// Pairs go with their sessions: the server is told by BADGE_GONE, on its own time.
    func settled(_ part: String) {
        let latest = Clock.monotonic() + 10_000_000_000
        while world.dispatcher.count > atRest, Clock.monotonic() < latest { sleep(until: Clock.monotonic() + 2_000_000) }
        let left = world.dispatcher.count
        check("the sessions of \(part) end with their clients (\(left) entries, \(atRest) at rest)", left <= atRest)
    }

    // The ring pair itself: a text leaf, a device, and what a ring sees of a batch's writes.
    do throws(NodeBulkChannel.Failure) {
        var status = try NodeBulkChannel(try root.open("status"), slots: 2, dataSize: 4096)
        check("a text leaf is read through a ring", try status.read(at: 0, count: 100) == text("ring status: ok\n"))
        var big = try NodeBulkChannel(try root.open("image"), slots: 8, dataSize: 8 * 8192)
        check("a device's megabyte is read through a ring, past a batch's 32 KiB", try big.read(at: 0, count: World.imageSize) == image)
        check("a read stops at the end of the node", try big.read(at: UInt64(World.imageSize - 5), count: 100) == Array(image[(World.imageSize - 5)...]))
        check("a read past the end is nothing", try big.read(at: UInt64(World.imageSize + 10), count: 10) == [])
        var out = try NodeBulkChannel(try root.open("out"), slots: 4, dataSize: 4 * 4096)
        let bytes = pattern(300_001, seed: 5)
        check("bytes are written through a ring", try out.write(at: 0, bytes) == bytes.count)
        check("and read back through it", try out.read(at: 0, count: bytes.count) == bytes)
        check("a batch sees what the ring wrote", try root.read("out", offset: 100_000, max: 64) == Array(bytes[100_000..<100_064]))
        _ = try root.write("out", offset: 10, [1, 2, 3])
        check("the ring sees what a batch wrote", try out.read(at: 8, count: 6) == [bytes[8], bytes[9], 1, 2, 3, bytes[13]])
        check("a write the node refuses is its entry's error", remote { () throws(NodeBulkChannel.Failure) in try status.write(at: 0, [1]) } == .unsupported)
        check("and the pair goes on", try status.read(at: 0, count: 4) == text("ring"))
        check("each pair and its session is the dispatcher's while it lasts", world.dispatcher.count > atRest)
    } catch { check("the ring pair's calls", false) }
    settled("the ring pairs")

    // What attach checks.
    do {
        var file = try root.open("status")
        let first = try? NodeBulkChannel(attachingTo: &file, slots: 2, dataSize: 4096)
        check("a file takes a ring", first != nil)
        check("a channel takes one pair only", remote { () throws(NodeBulkChannel.Failure) in try NodeBulkChannel(attachingTo: &file, slots: 2, dataSize: 4096) } == .exists)
        _ = consume first
        var directory = try NodeBulkChannel(try root.open("dir"), slots: 2, dataSize: 4096)
        check("a directory's bytes can't be read", remote { () throws(NodeBulkChannel.Failure) in try directory.read(at: 0, count: 10) } == .isDirectory)
        var target = try root.open("image")
        check("a data area past its memory is refused", try refused(&target, pages: 3, dataSize: 1 << 20) == .invalid)
        check("so is one whose end wraps", try refused(&target, pages: 3, dataSize: UInt64.max - 4096) == .invalid)
        check("rings that overlap the data are refused", try refused(&target, pages: 3, dataOffset: 4096) == .invalid)
        check("a slot count that is not a power of two is refused", try refused(&target, pages: 3, slots: 3) == .invalid)
        check("memory that can be resized is refused", try refused(&target, pages: 3, resizable: true) == .invalid)
        check("rings nobody made are refused", try refused(&target, pages: 3, made: false) == .invalid)
        check("and a good pair is taken after them", try refused(&target, pages: 3) == nil)
    }
    settled("the refused pairs")

    // NodeFile: messages first, the ring at the second full read.
    do throws(NodeFile.Failure) {
        var small = NodeFile(try root.open("status"))
        check("a small file is read as a message", try small.read(offset: 0, max: NodeFile.preferredIO) == text("ring status: ok\n") && !small.onRing)
        var file = NodeFile(try root.open("image"))
        check("a full read is a message", try file.read(offset: 0, max: NodeFile.preferredIO).count == NodeIPC.maxIO && !file.onRing)
        let second = try file.read(offset: UInt64(NodeIPC.maxIO), max: NodeFile.preferredIO)
        check("the second full one attaches", !second.isEmpty && file.onRing)
        var rest = second
        while true {
            let b = try file.read(offset: UInt64(NodeIPC.maxIO + rest.count), max: 50_000)
            if b.isEmpty { break }
            rest += b
        }
        check("reads ahead go to the end of the file, and stop there", rest == Array(image[NodeIPC.maxIO...]))
        check("the whole of it again", try readEverything(&file, size: NodeFile.preferredIO) == image)
        check("a read from elsewhere drops those ahead", try file.read(offset: 1_000_001, max: 10) == Array(image[1_000_001...]))
        check("a read at the end is empty", try file.read(offset: UInt64(World.imageSize), max: 10) == [])
        _ = try file.read(offset: 0, max: 10)
        try file.finish()
        check("finish doesn't wait for reads nobody will take", true)

        var out = NodeFile(try root.open("out"))
        let bytes = pattern(700_000 | 77, seed: 3)
        var done = 0
        while done < bytes.count {
            let n = min(NodeFile.preferredIO, bytes.count - done)
            try out.write(offset: UInt64(done), Array(bytes[done..<done + n]))
            done += n
        }
        check("writes go behind on the ring", out.onRing)
        try out.finish()
        check("and are all there", try root.stat("out", fields: NodeIPC.Fields.size).size == UInt64(bytes.count))
        try out.write(offset: 10, [9, 9, 9])
        var expected = bytes
        expected[10] = 9; expected[11] = 9; expected[12] = 9
        check("a read after writes sees them, those behind first", try out.read(offset: 8, max: 6) == [bytes[8], bytes[9], 9, 9, 9, bytes[13]])
        var again = NodeFile(try root.open("out"))
        check("a second file reads them all", try readEverything(&again, size: NodeFile.preferredIO) == expected)
    } catch { check("a NodeFile's calls", false) }
    settled("the NodeFiles")

    // A write behind that fails is said later.
    do {
        var disk = NodeFile(try root.open("disk"))
        var failure: NodeIPC.NodeError?
        do throws(NodeFile.Failure) {
            for i in 0..<8 { try disk.write(offset: UInt64(i * NodeFile.preferredIO), pattern(NodeFile.preferredIO)) }
            try disk.finish()
        } catch { if case .remote(let e) = error { failure = e } }
        check("a write past the end is an error said by a later call or finish", failure == .io)
        try? disk.finish()                                                               // a write that said it left others behind, which failed too
        do throws(NodeFile.Failure) {
            try disk.write(offset: 0, [1, 2, 3])
            try disk.finish()
            check("and then it goes on", try disk.read(offset: 0, max: 3) == [1, 2, 3])
        } catch { check("a NodeFile goes on after a failed write", false) }

        // A server that won't attach: a ring is already there.
        var held = try root.open("image")
        let other = try? NodeBulkChannel(attachingTo: &held, slots: 2, dataSize: 8192)
        var plain = NodeFile(held)
        do throws(NodeFile.Failure) {
            check("a file the server won't attach stays on messages, and reads right", try readEverything(&plain, size: NodeFile.preferredIO) == image && !plain.onRing)
        } catch { check("messages for good", false) }
        _ = consume other
    }
    settled("the failed writes")

    // FDIO's descriptors and whole files.
    let paths = Namespace()
    try paths.mount(fdio, at: "/r", create: true)
    FDIO.install(paths)
    do throws(Errno) {
        check("a long file read through a descriptor is all there", try FDIO.contents("/r/image") == image)
        check("so is a short one", try FDIO.contents("/r/status") == text("ring status: ok\n"))
        let feed = try FDIO.open("/r/feed", flags: OpenFlags.readOnly).get()
        var streamed = 0
        while streamed < 4 * NodeIPC.maxIO { streamed += try FDIO.read(feed, max: 4096).count }
        try FDIO.close(feed).get()
        check("and a stream's bytes come", streamed >= 4 * NodeIPC.maxIO)
        let bytes = pattern(600_000 | 5, seed: 11)
        try FDIO.write("/r/written", bytes)
        check("a long file written through one is all there", try FDIO.contents("/r/written") == bytes)
        try FDIO.write("/r/written", text("more"), append: true)
        check("what is appended follows it", try FDIO.contents("/r/written") == bytes + text("more"))
        try FDIO.write("/r/written", text("short"))
        check("and a file written again is cut first", try FDIO.contents("/r/written") == text("short"))
    } catch { check("FDIO's reads and writes (\(error.text))", false) }
    FDIO.replace(Namespace())

    // A namespace's mount keeps one session, and several threads of a program (Radharc's desk and its grants) call through it at once.
    let ns = Namespace()
    try ns.mount(mounted, at: "/t")
    let done = try Counter.create()
    let bad = Locked<Int>(0)
    var t = 0
    while t < 3 {
        let worker = try Thread.spawn {
            var n = 0
            while n < 100 {
                if ns.readText("/t/status") != "ring status: ok\n" { bad.withLock { $0 += 1 } }
                n += 1
            }
            try? done.add(1)
        }
        _ = worker.release()
        t += 1
    }
    try done.wait(until: 3)
    check("three threads' calls through one namespace mount all answer (\(bad.withLock { $0 }) failed)", bad.withLock { $0 } == 0)
    try ns.unmount("/t")
    try paths.unmount("/r")

    settled("the namespaces")
    _ = try root.stat()
}

/// Ends the test thread's run: main waits on it.
final class Finished: @unchecked Sendable {
    let bell: Counter
    init() throws(Status) { bell = try Counter.create() }
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    // The test runs on a thread: a program rc starts has a stack of 4 pages, and this one's frames are larger.
    do {
        _ = try Startup.run(at: startup)
        let finished = try Finished()
        let thread = try Thread.spawn {
            do { try run() } catch {
                Log.write("athanor: ringtest: FAILED setup\n")
                failedChecks += 1
            }
            try? finished.bell.add(1)
        }
        try finished.bell.wait(until: 1)
        _ = thread.release()
    } catch {
        Log.write("athanor: ringtest: FAILED start\n")
        failedChecks += 1
    }
    if failedChecks == 0 {
        Log.write("athanor: ringtest: all \(passed) checks passed\n")
    } else {
        Log.write("athanor: ringtest: \(failedChecks) of \(passed + failedChecks) checks FAILED\n")
    }
    Process.exit(code: failedChecks == 0 ? 0 : 1)
}
