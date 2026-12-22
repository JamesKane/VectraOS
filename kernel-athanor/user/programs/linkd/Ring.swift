// [BM] linkd's bulk rings (D103, design 02): a program of the session that moves a file of the terminal's tree in bulk attaches a queue pair to the
// file's node (NodeFile), and this serves it as 9P. The entries found ready together are one batch: their reads go to the terminal as Treads
// begun back to back, up to a window of them, and are answered as they come, so many are in flight at once on the one link (the link's tags tell
// the replies apart); their writes are sent in the order they came, each waiting for its Rwrite. Control stays on calls: `attach` is one.
import IPC
import Node
import NineP
import Sys

/// A ring attached to a file of the terminal's tree: the fids it holds on the terminal, opened when first needed and clunked when it ends.
final class NineRing: @unchecked Sendable {
    let session: UInt64
    let path: [String]
    var readFid: UInt32?
    var writeFid: UInt32?
    var closed = false
    var ring: NodeRing?
    /// Entries started and not yet taken by the ring's thread, and whether it has one.
    let lock = Lock()
    var started: [RingEntry] = []
    var working = false
    init(session: UInt64, path: [String]) { self.session = session; self.path = path }
}

/// A ring entry under way: its part of the data area is valid until `done`.
struct RingEntry: @unchecked Sendable {
    let op: UInt32
    let offset: UInt64
    let buffer: UnsafeMutableRawBufferPointer
    let done: @Sendable (Result<UInt32, NodeIPC.NodeError>) -> Void
}

/// How many Treads of one batch may be in flight at once.
let ringWindow = 32

extension NineLink {
    func isClosed(_ ring: NineRing) -> Bool { tableLock.lock(); defer { tableLock.unlock() }; return ring.closed }

    func ringStatus(_ e: NineError) -> Int32 {
        switch e {
        case .link: return NodeIPC.NodeError.io.rawValue
        case .remote(let text): return nodeError(text).rawValue
        }
    }

    /// The ring's fid for reading or writing the file, opened the first time.
    func ringFid(_ ring: NineRing, write: Bool) throws(NineError) -> UInt32 {
        if let f = write ? ring.writeFid : ring.readFid { return f }
        let (f, _) = try walk(ring.path)
        do throws(NineError) { _ = try call(.topen(fid: f, mode: write ? OpenMode.write : OpenMode.read)) } catch { clunk(f); throw error }
        if isClosed(ring) { clunk(f); throw .link }
        if write { ring.writeFid = f } else { ring.readFid = f }
        return f
    }

    /// The entries found ready together, done: each one's status and bytes moved, in the order given. Runs of reads go in flight together.
    func ringBatch(_ ring: NineRing, _ entries: [RingEntry]) -> [(status: Int32, count: UInt32)] {
        var out = [(status: Int32, count: UInt32)](repeating: (0, 0), count: entries.count)
        var i = 0
        while i < entries.count {
            if isClosed(ring) {
                while i < entries.count { out[i].status = NodeIPC.NodeError.io.rawValue; i += 1 }
                break
            }
            if entries[i].op == NodeBulk.read {
                var j = i
                while j < entries.count, entries[j].op == NodeBulk.read { j += 1 }
                ringReads(ring, entries, i, j, &out)
                i = j
            } else {
                ringWrite(ring, entries[i], &out[i])
                tableLock.lock(); ringWrites += 1; tableLock.unlock()
                i += 1
            }
        }
        return out
    }

    /// The reads `entries[from..<to]`, each cut in pieces of what a Tread takes; the Treads begun a window ahead of the Rreads taken.
    func ringReads(_ ring: NineRing, _ entries: [RingEntry], _ from: Int, _ to: Int,
                   _ out: inout [(status: Int32, count: UInt32)]) {
        let fid: UInt32
        do throws(NineError) { fid = try ringFid(ring, write: false) } catch {
            for k in from..<to { out[k].status = ringStatus(error) }
            return
        }
        var pieceEntry: [Int] = [], pieceAt: [Int] = [], pieceCount: [Int] = []
        let most = maxData
        for k in from..<to {
            var at = 0
            while at < entries[k].buffer.count {
                pieceEntry.append(k); pieceAt.append(at); pieceCount.append(min(most, entries[k].buffer.count - at))
                at += most
            }
        }
        var handles = [NinePending?](repeating: nil, count: pieceEntry.count)
        var dead = [Bool](repeating: false, count: out.count)
        var sent = 0, got = 0
        while got < pieceEntry.count {
            while sent < pieceEntry.count, sent - got < ringWindow {
                let k = pieceEntry[sent]
                if !dead[k] {
                    do throws(NineError) {
                        handles[sent] = try begin(.tread(fid: fid, offset: entries[k].offset + UInt64(pieceAt[sent]), count: UInt32(pieceCount[sent])))
                    } catch { out[k].status = ringStatus(error); out[k].count = 0; dead[k] = true }
                }
                sent += 1
            }
            let k = pieceEntry[got]
            if let h = handles[got] {
                handles[got] = nil
                do throws(NineError) {
                    let r = try reply(of: h)
                    if !dead[k] {
                        guard case .rread(let data) = r, data.count <= pieceCount[got] else { throw NineError.remote("i/o error") }
                        if !data.isEmpty {
                            unsafe data.withUnsafeBytes { b in
                                unsafe (entries[k].buffer.baseAddress! + pieceAt[got]).copyMemory(from: b.baseAddress!, byteCount: b.count)
                            }
                        }
                        out[k].count += UInt32(data.count)
                        if data.count < pieceCount[got] { dead[k] = true }                  // the file's end: what was asked past it is nothing
                    }
                } catch {
                    if !dead[k] { out[k].status = ringStatus(error); out[k].count = 0; dead[k] = true }
                }
            }
            got += 1
        }
    }

    /// One write, in pieces, each waited for before the next goes.
    func ringWrite(_ ring: NineRing, _ e: RingEntry, _ out: inout (status: Int32, count: UInt32)) {
        do throws(NineError) {
            let fid = try ringFid(ring, write: true)
            var at = 0
            while at < e.buffer.count {
                if isClosed(ring) { throw NineError.link }
                let n = min(maxData, e.buffer.count - at)
                let data = unsafe Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(e.buffer.baseAddress! + at), count: n))
                guard case .rwrite(let count) = try call(.twrite(fid: fid, offset: e.offset + UInt64(at), data: data)) else { throw NineError.remote("i/o error") }
                at += Int(count)
                out.count = UInt32(at)
                if Int(count) < n { return }
            }
        } catch {
            out.status = ringStatus(error)
            out.count = 0
        }
    }

    /// Serves the ring pair `bulk` for the channel `session` has on `node`, or says why not.
    func attachRing(_ bulk: consuming NodeIPC.Bulk, session: UInt64, node: UInt64) throws(NodeIPC.NodeError) {
        guard session != 0 else { throw .invalid }
        let path = ninePath(node)
        if nineWaitsAt(path) { throw .unsupported }                                      // a stream's reads wait for bytes and aren't at offsets
        var directory = path.isEmpty
        lock.lock()
        do throws(NineError) {
            let (f, qid) = try walk(path)
            if let qid, qid.type & QidType.dir != 0 { directory = true }
            clunk(f)
        } catch {
            lock.unlock()
            switch error {
            case .link: throw .io
            case .remote(let text): throw nodeError(text)
            }
        }
        lock.unlock()
        if directory { throw .isDirectory }
        let ring = NineRing(session: session, path: path)
        tableLock.lock()
        for r in rings where r.session == session { tableLock.unlock(); throw .exists }
        tableLock.unlock()
        guard let dispatcher = ringDispatcher else { throw .unsupported }
        let served = try NodeRing(bulk, dispatcher: dispatcher) { [self] op, offset, data, done in
            startEntry(ring, RingEntry(op: op, offset: offset, buffer: data, done: done))
        }
        tableLock.lock()
        ring.ring = served
        rings.append(ring)
        tableLock.unlock()
    }

    /// An entry of `ring`, on the rings' dispatcher: given to the ring's thread, which is made when there is none and takes what has gathered
    /// each time it comes for more.
    func startEntry(_ ring: NineRing, _ entry: RingEntry) {
        let first = ring.lock.withLock { () -> Bool in
            ring.started.append(entry)
            defer { ring.working = true }
            return !ring.working
        }
        guard first else { return }
        tableLock.lock(); workers += 1; tableLock.unlock()
        if (try? Thread.spawn { [self] in ringWork(ring) }.release()) == nil { ringWork(ring) }
    }

    func ringWork(_ ring: NineRing) {
        while true {
            let entries = ring.lock.withLock { () -> [RingEntry] in
                let taken = ring.started
                ring.started = []
                if taken.isEmpty { ring.working = false }
                return taken
            }
            if entries.isEmpty { break }
            tableLock.lock()
            ringServed += entries.count
            if entries.count > ringPeak { ringPeak = entries.count }
            tableLock.unlock()
            let out = ringBatch(ring, entries)
            for (e, r) in zip(entries, out) { e.done(r.status == 0 ? .success(r.count) : .failure(NodeIPC.NodeError(rawValue: r.status) ?? .io)) }
        }
        tableLock.lock(); workers -= 1; tableLock.unlock()
    }

    /// The channel `session` ended: its ring is served no more, and its fids on the terminal go.
    func ringEnded(session: UInt64) {
        tableLock.lock()
        var found: NineRing?
        var i = 0
        while i < rings.count {
            if rings[i].session == session { found = rings[i]; rings.remove(at: i) } else { i += 1 }
        }
        var fids: [UInt32] = []
        if let r = found {
            r.closed = true
            if let f = r.readFid { fids.append(f); r.readFid = nil }
            if let f = r.writeFid { fids.append(f); r.writeFid = nil }
        }
        tableLock.unlock()
        found?.ring?.close(); found?.ring = nil
        for f in fids { clunk(f) }
    }

    /// A session ends: every ring is served no more.
    func closeRings() {
        tableLock.lock()
        let live = rings
        rings = []
        for r in live { r.closed = true }
        tableLock.unlock()
        for r in live { r.ring?.close(); r.ring = nil }
    }

    /// The entries the rings of the session answered, how many of them were writes, and the most found ready at once; the rings are forgotten.
    func takeRingStats() -> (served: Int, writes: Int, peakReady: Int) {
        tableLock.lock(); defer { tableLock.unlock() }
        let served = ringServed, peak = ringPeak
        ringServed = 0; ringPeak = 0
        let writes = ringWrites
        ringWrites = 0
        return (served, writes, peak)
    }
}
