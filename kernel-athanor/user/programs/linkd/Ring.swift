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
    var server: NodeBulkServer?
    init(session: UInt64, path: [String]) { self.session = session; self.path = path }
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
    func ringBatch(_ ring: NineRing, _ entries: [(op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer)]) -> [(status: Int32, count: UInt32)] {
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
    func ringReads(_ ring: NineRing, _ entries: [(op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer)], _ from: Int, _ to: Int,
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
    func ringWrite(_ ring: NineRing, _ e: (op: UInt32, offset: UInt64, buffer: UnsafeMutableRawBufferPointer), _ out: inout (status: Int32, count: UInt32)) {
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

    /// Serves the queue pair `bulk` is half of for the channel `session` has on `node`: the server's half, or why not.
    func attachRing(_ bulk: consuming NodeIPC.Bulk, session: UInt64, node: UInt64) throws(NodeIPC.NodeError) -> NodeIPC.Bulk {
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
        guard let server = NodeBulkServer(bulk, io: { _, _, _ throws(NodeIPC.NodeError) in throw NodeIPC.NodeError.unsupported },
                                          batch: { [self] entries in ringBatch(ring, entries) }),
              let answer = server.takeReply()
        else { throw .invalid }
        ring.server = server
        tableLock.lock()
        rings.append(ring)
        ringServers.append(server)
        tableLock.unlock()
        do throws(Status) { try server.start() } catch {
            ringEnded(session: session)
            throw .io
        }
        return answer
    }

    /// The channel `session` ended: its ring's thread is told to stop, and its fids on the terminal go.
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
        found?.server?.close()
        for f in fids { clunk(f) }
    }

    /// A session ends: every ring is told to stop.
    func closeRings() {
        tableLock.lock()
        let live = rings
        rings = []
        for r in live { r.closed = true }
        tableLock.unlock()
        for r in live { r.server?.close() }
    }

    /// Whether a ring's thread is still serving.
    func ringsRunning() -> Bool {
        tableLock.lock(); defer { tableLock.unlock() }
        for s in ringServers where s.isRunning { return true }
        return false
    }

    /// The entries the rings of the session answered, how many of them were writes, and the most found ready at once; the rings are forgotten.
    func takeRingStats() -> (served: Int, writes: Int, peakReady: Int) {
        tableLock.lock(); defer { tableLock.unlock() }
        var served = 0, peak = 0
        for s in ringServers { served += s.served; if s.peakReady > peak { peak = s.peakReady } }
        ringServers = []
        let writes = ringWrites
        ringWrites = 0
        return (served, writes, peak)
    }
}
