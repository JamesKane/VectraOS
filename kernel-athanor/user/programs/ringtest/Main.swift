// [BM] ringtest: Node's bulk ring (design 02, D103), in one program: a Tree served over a real endpoint on a thread, and a client of it that
// attaches queue pairs, reads and writes through them, and checks the bytes, how many entries were in flight (the client's peak, the server's
// most ready in one pass: counts, not times), what a bad half or a bad entry is answered, and that a pair's thread ends with its session.
// D103's checks: a file's first full read is a message and its second attaches; a server that refuses keeps it on messages; a write's error
// comes back at the next write or at finish; a read after writes sees them; reads ahead stop at the file's end. And FDIO's: a descriptor's
// long read goes on a channel of its own with a ring, a short one or a stream's stays on its fid, and a long file written goes on a ring.
import FDIO
import IPC
import Node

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

final class World: @unchecked Sendable {
    let tree = Tree()
    static let imageSize = 1_000_003
    static let diskSize = 300_000
    var disk = pattern(diskSize)
}

/// What a failed call said, as its NodeError (nil: it didn't fail that way).
func remote<R: ~Copyable>(_ body: () throws(IPCError<NodeIPC.NodeError>) -> R) -> NodeIPC.NodeError? {
    do { _ = try body() } catch { if case .remote(let e) = error { return e } }
    return nil
}

func stand(_ world: World) {
    let tree = world.tree
    tree.file("status", in: tree.root) { text("ring status: ok\n") }
    let image = tree.file("image", in: tree.root) { [] }
    image.ranged = { offset, count in
        let at = Int(offset)
        guard at < World.imageSize else { return [] }
        let n = min(count, World.imageSize - at)
        var out = [UInt8](repeating: 0, count: n)
        var i = 0
        while i < n { out[i] = UInt8(truncatingIfNeeded: (at + i) &* 7 &+ ((at + i) >> 9)); i += 1 }
        return out
    }
    image.deviceSize = { UInt64(World.imageSize) }
    let disk = tree.file("disk", in: tree.root) { [] }
    disk.ranged = { offset, count in
        let at = Int(offset)
        guard at < world.disk.count else { return [] }
        return Array(world.disk[at..<min(world.disk.count, at + count)])
    }
    disk.deviceSize = { UInt64(World.diskSize) }
    disk.writer = { offset, data in
        if Int(offset) + data.count > world.disk.count { return .io }
        var i = 0
        while i < data.count { world.disk[Int(offset) + i] = data[i]; i += 1 }
        return nil
    }
    tree.bytes("out", in: tree.root)
    tree.stream("feed", in: tree.root, StreamSource(take: { _, max in [UInt8](repeating: 7, count: max) }))
    tree.directory("dir", in: tree.root)
    tree.root.creatable = true  // FDIO's whole-file write makes its file
    ipcOnGone = { session, _ in if session != 0 { tree.sessionEnded(session) } }
}

func serve(_ world: World, endpoint raw: UInt64) {
    let tree = world.tree
    let service = IPCService(endpoint: Handle(raw: raw), rootNode: 0)
    var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
    server.connection.deferral = tree.deferral
    ipcAfterServe = { tree.commitWaits() }
    try? service.serve(&server)
}

/// A half no server may accept: `region` of `pages`, naming `dataOffset` and `dataSize`.
func badHalf(pages: UInt64, slots: UInt32, dataOffset: UInt64, dataSize: UInt64, resizable: Bool = false) throws(Status) -> NodeIPC.Bulk {
    let region: Handle
    if resizable {
        let r = sys(Call.memCreate, pages, 4, 8)
        guard r.status == 0 else { throw Status.invalid }
        region = Handle(raw: r.r1)
    } else {
        region = try Memory.create(pages: pages)
    }
    let c = try Counter.create()
    var m: Handle?, s: Handle?
    try c.duplicate().take(memory: &m, signal: &s)
    guard let bm = m, let bs = s else { throw Status.invalid }
    let copy = try region.duplicate(Rights.mapRead | Rights.inspect | Rights.grant)
    return NodeIPC.Bulk(region: copy, bellMemory: bm, bellSignal: bs, slots: slots, dataOffset: dataOffset, dataSize: dataSize)
}

/// What a server says to a half: its error (nil: it took it).
func refused(_ half: consuming NodeIPC.Bulk, _ target: inout NodeIPC.NodeClient) -> NodeIPC.NodeError? {
    do throws(IPCError<NodeIPC.NodeError>) { _ = try target.attach(half) } catch { if case .remote(let e) = error { return e } }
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
    let world = World()
    stand(world)
    let tree = world.tree
    let endpoint = try Endpoint.create()
    let cap = try endpoint.duplicate(Rights.call | Rights.grant)
    let mounted = try endpoint.duplicate(Rights.call | Rights.grant)
    let fdio = try endpoint.duplicate(Rights.call | Rights.grant)
    let raw = endpoint.release()
    let thread = try Thread.spawn { serve(world, endpoint: raw) }
    _ = thread.release()
    let session = try IPCSession.attach(to: cap)
    var root = NodeIPC.NodeClient(session: session)
    let image = pattern(World.imageSize)

    // The queue pair itself: a text leaf, a device, and what a ring sees of a batch's writes.
    do throws(NodeBulkChannel.Failure) {
        var status = try NodeBulkChannel(try root.open("status"), slots: 2, dataSize: 4096)
        check("a text leaf is read through a ring", try status.read(at: 0, count: 100) == text("ring status: ok\n"))
        var big = try NodeBulkChannel(try root.open("image"), slots: 8, dataSize: 8 * 8192)
        check("a device's megabyte is read through a ring, past a batch's 32 KiB", try big.read(at: 0, count: World.imageSize) == image)
        check("a read stops at the end of the node", try big.read(at: UInt64(World.imageSize - 5), count: 100) == Array(image[(World.imageSize - 5)...]))
        check("a read past the end is nothing", try big.read(at: UInt64(World.imageSize + 10), count: 10) == [])
        let peak = big.peakInFlight
        let stats = tree.ringStats
        check("the client had a slot's worth of entries in flight at once (\(peak))", peak == 8)
        check("the server found them ready together (\(stats.peakReady))", stats.peakReady >= 4 && stats.served >= 16)
        var out = try NodeBulkChannel(try root.open("out"), slots: 4, dataSize: 4 * 4096)
        let bytes = pattern(300_001, seed: 5)
        check("bytes are written through a ring", try out.write(at: 0, bytes) == bytes.count)
        check("and read back through it", try out.read(at: 0, count: bytes.count) == bytes)
        check("a batch sees what the ring wrote", try root.read("out", offset: 100_000, max: 64) == Array(bytes[100_000..<100_064]))
        try root.write("out", offset: 10, [1, 2, 3])
        check("the ring sees what a batch wrote", try out.read(at: 8, count: 6) == [bytes[8], bytes[9], 1, 2, 3, bytes[13]])
        check("a write the node refuses is its entry's error", remote { () throws(NodeBulkChannel.Failure) in try status.write(at: 0, [1]) } == .unsupported)
        check("and the pair goes on", try status.read(at: 0, count: 4) == text("ring"))
        let wrong = try big.askRaw(op: NodeBulk.read, offset: 0, length: 1 << 20, at: 0)
        check("an entry that names more than the data area is refused", wrong == .invalid)
        let outside = try big.askRaw(op: NodeBulk.read, offset: 0, length: 8, at: 8 * 8192 - 4)
        check("so is one that ends outside it", outside == .invalid)
        let unknown = try big.askRaw(op: 9, offset: 0, length: 8, at: 0)
        check("an unknown operation too", unknown == .invalid)
        check("and the pair goes on after them", try big.read(at: 0, count: 8) == Array(image[0..<8]))
    } catch { check("the queue pair's calls", false) }

    // What attach checks.
    var file = try root.open("status")
    let first = try? NodeBulkChannel(attachingTo: &file, slots: 2, dataSize: 4096)
    check("a file takes a ring", first != nil)
    check("a channel takes one pair only", remote { () throws(NodeBulkChannel.Failure) in try NodeBulkChannel(attachingTo: &file, slots: 2, dataSize: 4096) } == .exists)
    var directory = try root.open("dir")
    check("a directory takes none", remote { () throws(NodeBulkChannel.Failure) in try NodeBulkChannel(attachingTo: &directory, slots: 2, dataSize: 4096) } == .isDirectory)
    var feed = try root.open("feed")
    check("a stream takes none", remote { () throws(NodeBulkChannel.Failure) in try NodeBulkChannel(attachingTo: &feed, slots: 2, dataSize: 4096) } == .unsupported)
    var target = try root.open("image")
    check("a data area not at a page is refused", refused(try badHalf(pages: 4, slots: 4, dataOffset: 2048, dataSize: 1024), &target) == .invalid)
    check("a region too small for what it names is refused", refused(try badHalf(pages: 1, slots: 4, dataOffset: 4096, dataSize: 1 << 20), &target) == .invalid)
    check("a data area past what a server will make is refused", refused(try badHalf(pages: 4, slots: 4, dataOffset: 4096, dataSize: 1 << 30), &target) == .invalid)
    check("a slot count that is not a power of two is refused", refused(try badHalf(pages: 4, slots: 3, dataOffset: 4096, dataSize: 4096), &target) == .invalid)
    check("a region that can be resized is refused", refused(try badHalf(pages: 4, slots: 4, dataOffset: 4096, dataSize: 4096, resizable: true), &target) == .invalid)
    check("a header nobody formatted is refused", refused(try badHalf(pages: 4, slots: 4, dataOffset: 4096, dataSize: 4096), &target) == .invalid)

    // NodeFile: messages first, the ring at the second full read.
    NodeFile.ringSlots = 8
    NodeFile.ringData = 8 * 65536
    var small = NodeFile(try root.open("status"))
    do throws(NodeFile.Failure) {
        check("a small file is read as a message", try small.read(offset: 0, max: NodeFile.preferredIO) == text("ring status: ok\n") && !small.onRing)
        var file = NodeFile(try root.open("image"))
        check("a full read is a message", try file.read(offset: 0, max: NodeFile.preferredIO).count == NodeIPC.maxIO && !file.onRing)
        check("the second full one attaches", try file.read(offset: UInt64(NodeIPC.maxIO), max: NodeFile.preferredIO).count == NodeIPC.maxIO && file.onRing)
        var rest: [UInt8] = []
        var at = 2 * NodeIPC.maxIO
        while true {
            let b = try file.read(offset: UInt64(at), max: 50_000)
            if b.isEmpty { break }
            rest += b
            at += b.count
        }
        check("reads ahead go to the end of the file, and stop there", rest == Array(image[(2 * NodeIPC.maxIO)...]))
        check("with several in flight (\(file.peakInFlight))", file.peakInFlight >= 4)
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

    // A write behind that fails is said later.
    var disk = NodeFile(try root.open("disk"))
    var failure: NodeIPC.NodeError?
    do throws(NodeFile.Failure) {
        for i in 0..<8 { try disk.write(offset: UInt64(i * NodeFile.preferredIO), pattern(NodeFile.preferredIO)) }
        try disk.finish()
    } catch { if case .remote(let e) = error { failure = e } }
    check("a write past the end is an error said by a later call or finish", failure == .io)
    check("it was on the ring", disk.onRing)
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

    // A stream has no length: messages.
    var stream = NodeFile(try root.open("feed"))
    do throws(NodeFile.Failure) {
        for _ in 0..<4 { _ = try stream.read(offset: 0, max: NodeFile.preferredIO) }
    } catch { check("a stream's reads", false) }
    check("a stream stays on messages", !stream.onRing)

    // FDIO's descriptors and whole-file writes.
    try FS.mount("/r", fdio)
    var step = "open"
    do throws(FSError) {
        let before = tree.ringStats.served
        let fd = try FS.open("/r/image")
        var got: [UInt8] = []
        var rang = false
        while true {
            let b = try FS.read(fd, max: 4096)
            if b.isEmpty { break }
            got += b
            if FS.onRing(fd) { rang = true }
        }
        FS.close(fd)
        check("a descriptor's long read is all there", got == image)
        check("and went on a ring of its own after two messages' worth", rang && tree.ringStats.served > before)
        step = "short"
        let short = try FS.open("/r/status")
        check("a short file's descriptor reads it whole", try FS.read(short, max: 4096) == text("ring status: ok\n") && !FS.onRing(short))
        FS.close(short)
        step = "stream"
        let feed = try FS.open("/r/feed")
        var streamed = 0
        while streamed < 4 * NodeIPC.maxIO { streamed += try FS.read(feed, max: 4096).count }
        check("a stream's descriptor stays on its fid", !FS.onRing(feed))
        FS.close(feed)
        let bytes = pattern(600_000 | 5, seed: 11)
        let served = tree.ringStats.served
        step = "write"
        try FS.writeFile("/r/written", bytes)
        step = "read back"
        check("a long file written goes on a ring", tree.ringStats.served > served)
        check("and is all there", try FS.readFile("/r/written") == bytes)
    } catch { check("FDIO's reads and writes (\(step): \(error))", false) }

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
                if (try? ns.stat("/t/status")) == nil { bad.withLock { $0 += 1 } }
                n += 1
            }
            try? done.add(1)
        }
        _ = worker.release()
        t += 1
    }
    try done.wait(until: 3)
    check("three threads' calls through one namespace mount all answer (\(bad.withLock { $0 }) failed)", bad.withLock { $0 } == 0)

    // Pairs go with their sessions.
    check("several pairs are attached now", tree.ringCount >= 2)
    _ = consume first
    _ = consume small; _ = consume disk; _ = consume plain; _ = consume stream
    _ = consume file; _ = consume directory; _ = consume feed; _ = consume target
    _ = consume root
    // Waited for as long as it takes (the server is told by BADGE_GONE, on its own time): a pair that never ends fails the boot's cap.
    while tree.ringCount > 0 || tree.ringThreads > 0 { sleep(until: Clock.monotonic() + 2_000_000) }
    check("pairs end with their sessions, and their threads with them (\(tree.ringCount) pairs, \(tree.ringThreads) threads)", tree.ringCount == 0 && tree.ringThreads == 0)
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
