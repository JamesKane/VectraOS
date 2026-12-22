// [BM] linkd's 9P: a synchronous client of the terminal's tree over the byte link (the console), and a Node handler that serves that tree to the
// programs of a session. Each Node request is one or a few 9P exchanges on fids made for it and clunked after: a node is an id, its path from
// the terminal's root kept in a table. One request is served at a time, and the link belongs to it for that time (the lock).
import IPC
import Node
import CpuProtocol
import NineP
import Sys
import VirtioConsole

enum NineError: Error { case link, remote(String) }

/// A request sent and not yet answered: its tag, and the reply when it comes.
final class NinePending: @unchecked Sendable {
    let tag: UInt16
    let isRead: Bool
    var reply: Fcall?
    var cancelled = false
    init(tag: UInt16, isRead: Bool) { self.tag = tag; self.isRead = isRead }
}

/// The terminal's side of the link: bytes in, whole messages out. Any thread may call: each request is sent whole under the send lock, and its
/// reply goes to the thread that waits for its tag. Whichever waiter finds nobody reading reads the link for all of them (there is no interrupt
/// here, so the link is polled), and only while a request is outstanding: what comes between sessions is the next session's command.
final class NineLink: @unchecked Sendable {
    let console: VirtioConsole
    /// One batch of Node operations at a time, and the end of a session.
    let lock = Lock()
    /// The tables below; held briefly, never across a wait or a send.
    let tableLock = Lock()
    let sendLock = Lock()
    var buffer: [UInt8] = []
    var pending: [NinePending] = []
    var readerBusy = false
    var nextTag: UInt16 = 1
    var nextFid: UInt32 = 1
    var msize: UInt32 = 16384
    /// Requests that refuse to go while a session ends.
    var cancelled = false
    var readsInFlight = 0
    var readsPeak = 0
    /// Threads answering deferred calls and rings.
    var workers = 0
    /// The bulk rings of the session's programs (Ring.swift), and the dispatcher their doorbells wake.
    var rings: [NineRing] = []
    var ringDispatcher: IPCDispatcher?
    /// The entries the session's rings answered, how many of them were writes, and the most taken at once.
    var ringServed = 0, ringWrites = 0, ringPeak = 0
    /// What `sayOnce` has said this session.
    var said: [String] = []

    init(_ console: VirtioConsole) { self.console = console }

    /// More bytes, waiting for them (polling; the link has no interrupt here).
    func fill() {
        while true {
            let more = console.receive()
            if !more.isEmpty { buffer += more; return }
            sleep(until: Clock.monotonic() + 1_000_000)
        }
    }

    /// The command record that opens a session.
    func readCommand() -> [UInt8]? {
        while true {
            switch CpuProtocol.command(buffer) {
            case .invalid: return nil
            case .whole(let command, let used): buffer.removeFirst(used); return command
            case .partial: fill()
            }
        }
    }

    /// Takes in what the link has, and hands each whole reply to the request with its tag (one reader at a time; a reply no one waits for, such as
    /// one after its request was flushed, goes). False if nothing came.
    func pump() -> Bool {
        let more = console.receive()
        if more.isEmpty { return false }
        buffer += more
        while buffer.count >= 4, let size = Message.size(Array(buffer.prefix(4))) {
            if size > Int(msize) + 64 {                                               // not 9P: nothing waiting can be answered
                tableLock.lock()
                for e in pending { e.cancelled = true }
                tableLock.unlock()
                buffer = []
                return true
            }
            if buffer.count < size { break }
            let whole = Array(buffer.prefix(size))
            buffer.removeFirst(size)
            guard let m = Message.decode(whole) else { continue }
            tableLock.lock()
            var i = 0
            while i < pending.count { if pending[i].tag == m.tag { pending[i].reply = m.fcall; break }; i += 1 }
            tableLock.unlock()
        }
        return true
    }

    /// One exchange: the T-message sent, and its reply (by its tag) waited for. An Rerror throws its text. `flushing`: a request made while a session
    /// ends, which is let through.
    func call(_ fcall: Fcall, flushing: Bool = false) throws(NineError) -> Fcall {
        try reply(of: try begin(fcall, flushing: flushing))
    }

    /// A request sent, its reply not waited for: several may be begun and then answered in any order, which is how reads go in flight together.
    func begin(_ fcall: Fcall, flushing: Bool = false) throws(NineError) -> NinePending {
        let isRead: Bool
        if case .tread = fcall { isRead = true } else { isRead = false }
        tableLock.lock()
        if cancelled && !flushing { tableLock.unlock(); throw .link }
        var tag = NineP.noTag
        if fcall.type != FcallType.tversion {
            while true {
                tag = nextTag; nextTag = nextTag == 0xfffe ? 1 : nextTag + 1
                var used = false
                for e in pending where e.tag == tag { used = true }
                if !used { break }
            }
        }
        let entry = NinePending(tag: tag, isRead: isRead)
        pending.append(entry)
        if isRead { readsInFlight += 1; if readsInFlight > readsPeak { readsPeak = readsInFlight } }
        tableLock.unlock()
        guard let bytes = Message(tag: tag, fcall).encode() else { drop(entry); throw .link }
        var sent = 0                                                                  // the console takes 4096 bytes at a time; the link is a byte stream
        sendLock.lock()
        while sent < bytes.count {
            let n = min(4096, bytes.count - sent)
            do throws(Status) { try console.send(Array(bytes[sent..<(sent + n)])) } catch {
                sendLock.unlock()
                drop(entry)
                throw .link
            }
            sent += n
        }
        sendLock.unlock()
        return entry
    }

    /// A request given up on: its reply, if it comes, goes to no one.
    func drop(_ entry: NinePending) {
        tableLock.lock()
        retire(entry)
        tableLock.unlock()
    }

    /// Takes `entry` out of the table (the table lock held).
    func retire(_ entry: NinePending) {
        if entry.isRead { readsInFlight -= 1 }
        var i = 0
        while i < pending.count { if pending[i] === entry { pending.remove(at: i); return }; i += 1 }
    }

    /// The reply to a request begun, waited for. An Rerror throws its text.
    func reply(of entry: NinePending) throws(NineError) -> Fcall {
        while true {
            tableLock.lock()
            if let f = entry.reply {
                retire(entry)
                tableLock.unlock()
                if case .rerror(let text) = f { throw .remote(text) }
                return f
            }
            if entry.cancelled { retire(entry); tableLock.unlock(); throw .link }
            let reading = !readerBusy
            if reading { readerBusy = true }
            tableLock.unlock()
            var came = false
            if reading {
                came = pump()
                tableLock.lock(); readerBusy = false; tableLock.unlock()
            }
            if !came { sleep(until: Clock.monotonic() + 1_000_000) }
        }
    }

    /// A session ends: what is outstanding is flushed (the waiting reads of dev/cons and dev/cpunote), the threads that waited for it end, and
    /// the calls they held are dropped. Returns how many reads were in flight at most, since the last time.
    func endSession(_ held: IPCDeferral) -> Int {
        closeRings()
        tableLock.lock()
        cancelled = true
        var tags: [UInt16] = []
        for e in pending { tags.append(e.tag); e.cancelled = true }
        tableLock.unlock()
        for old in tags { _ = try? call(.tflush(oldtag: old), flushing: true) }
        while true {
            tableLock.lock()
            let n = workers
            tableLock.unlock()
            if n == 0 { break }
            sleep(until: Clock.monotonic() + 1_000_000)
        }
        held.dropAll()
        tableLock.lock()
        cancelled = false
        said = []
        let peak = readsPeak
        readsPeak = 0
        tableLock.unlock()
        return peak
    }

    /// Says `text` if this session has not said it yet.
    func sayOnce(_ text: String) {
        tableLock.lock()
        var seen = false
        for t in said where t == text { seen = true }
        if !seen { said.append(text) }
        tableLock.unlock()
        if !seen { say(text) }
    }

    func fid() -> UInt32 { tableLock.lock(); defer { tableLock.unlock() }; defer { nextFid += 1 }; return nextFid }

    /// Version and attach: the root fid is 0.
    func start() throws(NineError) {
        let v = try call(.tversion(msize: msize, version: NineP.version))
        if case .rversion(let m, _) = v, m >= NineP.minMessage, m < msize { msize = m }
        _ = try call(.tattach(fid: 0, afid: NineP.noFid, uname: "none", aname: ""))
    }

    /// A fid at `path` (walked in runs of 16), which the caller clunks; the qid of its last name (nil for the root).
    func walk(_ path: [String]) throws(NineError) -> (fid: UInt32, qid: Qid?) {
        let f = fid()
        var last: Qid?
        var at = 0
        var source: UInt32 = 0
        repeat {
            let names = Array(path[at..<min(path.count, at + NineP.maxWalk)])
            do throws(NineError) {
                let r = try call(.twalk(fid: source, newfid: f, names: names))
                guard case .rwalk(let qids) = r, qids.count == names.count else { throw NineError.remote("file does not exist") }
                last = qids.last
            } catch { if source == f { _ = try? call(.tclunk(fid: f)) }; throw error }
            at += names.count
            source = f
        } while at < path.count
        return (f, last)
    }

    func clunk(_ f: UInt32) { _ = try? call(.tclunk(fid: f)) }

    var maxData: Int { Int(msize - NineP.ioHeader) }
}

/// The paths nodes stand for: id 0 is the root.
nonisolated(unsafe) var ninePaths: [[String]] = [[]]
/// Guards `ninePaths`: the serve thread and the threads answering deferred calls use it.
let ninePathLock = Lock()

func ninePath(_ id: UInt64) -> [String] {
    ninePathLock.lock(); defer { ninePathLock.unlock() }
    return Int(id) < ninePaths.count ? ninePaths[Int(id)] : []
}
nonisolated(unsafe) var nineLink: NineLink?

func ninePathID(_ path: [String]) -> UInt64 {
    ninePathLock.lock(); defer { ninePathLock.unlock() }
    var i = 0
    while i < ninePaths.count {
        let p = ninePaths[i]
        if p.count == path.count {
            var same = true, k = 0
            while k < p.count { if !p[k].utf8.elementsEqual(path[k].utf8) { same = false; break }; k += 1 }
            if same { return UInt64(i) }
        }
        i += 1
    }
    ninePaths.append(path)
    return UInt64(ninePaths.count - 1)
}

func nodeError(_ text: String) -> NodeIPC.NodeError {
    func has(_ w: String) -> Bool {
        let a = Array(text.utf8), b = Array(w.utf8)
        if a.count < b.count { return false }
        var i = 0
        while i + b.count <= a.count { if Array(a[i..<(i + b.count)]) == b { return true }; i += 1 }
        return false
    }
    if has("does not exist") { return .notFound }
    if has("not a directory") { return .notDirectory }
    if has("is a directory") { return .isDirectory }
    if has("already exists") { return .exists }
    if has("permission") { return .denied }
    if has("not empty") { return .notEmpty }
    if has("not supported") { return .unsupported }
    return .io
}

func nodeQid(_ q: Qid) -> NodeIPC.Qid {
    NodeIPC.Qid(path: q.path, version: q.version, kind: q.type & QidType.dir != 0 ? .directory : .file)
}

func nodeStat(_ d: Dir) -> NodeIPC.Stat {
    NodeIPC.Stat(qid: nodeQid(d.qid), name: d.name, size: d.length, modified: Int64(d.mtime) * 1_000_000_000, attributes: [])
}

/// The operations of one Node batch on the terminal's tree.
func nineRun(_ link: NineLink, _ ops: [NodeIPC.Op], from start: UInt64) -> (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64) {
    var results: [NodeIPC.Outcome] = []
    var path = ninePath(start)
    var index: UInt32 = 0
    func fail(_ e: NodeIPC.NodeError) -> NodeIPC.Failure { NodeIPC.Failure(index: index, code: e.rawValue) }
    if ops.count > NodeIPC.maxOps { return ([], NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.tooManyOps.rawValue), start) }
    for op in ops {
        do throws(NineError) {
            switch op {
            case .walk(let names):
                if names.count > NodeIPC.maxWalk { return (results, fail(.tooManyNames), ninePathID(path)) }
                for n in names where !NodeIPC.isValidName(n) { return (results, fail(.badName), ninePathID(path)) }
                let target = path + names
                var qids: [NodeIPC.Qid] = []
                if !names.isEmpty {
                    let (f, _) = try link.walk(path)
                    defer { link.clunk(f) }
                    let g = link.fid()
                    let r = try link.call(.twalk(fid: f, newfid: g, names: names))
                    guard case .rwalk(let q) = r, q.count == names.count else { return (results, fail(.notFound), ninePathID(path)) }
                    for x in q { qids.append(nodeQid(x)) }
                    link.clunk(g)
                }
                path = target
                results.append(.walked(qids))
            case .stat:
                let (f, _) = try link.walk(path)
                defer { link.clunk(f) }
                guard case .rstat(let bytes) = try link.call(.tstat(fid: f)), let d = Dir.decode(bytes) else { return (results, fail(.io), ninePathID(path)) }
                var s = nodeStat(d)
                if path.isEmpty { s.name = "" }
                results.append(.stat(s))
            case .readdir(let cursor, let max, _):
                let (f, _) = try link.walk(path)
                defer { link.clunk(f) }
                _ = try link.call(.topen(fid: f, mode: OpenMode.read))
                var all: [UInt8] = []
                var offset: UInt64 = 0
                while true {
                    guard case .rread(let data) = try link.call(.tread(fid: f, offset: offset, count: UInt32(link.maxData))) else { break }
                    if data.isEmpty { break }
                    all += data
                    offset += UInt64(data.count)
                }
                let dirs = Dir.decodeAll(all) ?? []
                var entries: [NodeIPC.Stat] = []
                var i = Int(cursor)
                while i < dirs.count, entries.count < Int(max) { entries.append(nodeStat(dirs[i])); i += 1 }
                results.append(.dir(NodeIPC.DirBatch(entries: entries, next: UInt64(i), done: i >= dirs.count)))
            case .read(let offset, let max):
                let (f, _) = try link.walk(path)
                defer { link.clunk(f) }
                _ = try link.call(.topen(fid: f, mode: OpenMode.read))
                // As much as asked for, in as many Treads as the link's message takes, begun together so they are in flight at once.
                let want = min(Int(max), NodeIPC.maxIO), piece = link.maxData
                var begun: [NinePending] = []
                var asked: [Int] = []
                var at = 0
                var failure: NineError?
                while at < want, begun.count < ringWindow {
                    let n = min(piece, want - at)
                    do throws(NineError) { begun.append(try link.begin(.tread(fid: f, offset: offset + UInt64(at), count: UInt32(n)))) } catch { failure = error; break }
                    asked.append(n)
                    at += n
                }
                // A read of dev/cons or dev/cpunote is at the terminal now, waiting there: said once a session (what a test waits for).
                if nineWaitsAt(path), !begun.isEmpty { link.sayOnce("a read of dev/" + path[1] + " waits") }
                var data: [UInt8] = []
                var ended = false
                for (k, h) in begun.enumerated() {
                    do throws(NineError) {
                        let r = try link.reply(of: h)
                        guard case .rread(let d) = r else { throw NineError.link }
                        if !ended { data += d; if d.count < asked[k] { ended = true } }
                    } catch { if failure == nil { failure = error } }
                }
                if let failure { throw failure }
                results.append(.data(data))
            case .write(let offset, let data):
                if data.count > NodeIPC.maxIO { return (results, fail(.invalid), ninePathID(path)) }
                let (f, _) = try link.walk(path)
                defer { link.clunk(f) }
                _ = try link.call(.topen(fid: f, mode: OpenMode.write))
                var at = 0
                while at < data.count {
                    let n = min(data.count - at, link.maxData)
                    guard case .rwrite(let count) = try link.call(.twrite(fid: f, offset: offset + UInt64(at), data: Array(data[at..<(at + n)]))) else { return (results, fail(.io), ninePathID(path)) }
                    if count == 0 { break }
                    at += Int(count)
                }
                results.append(.wrote(UInt32(at)))
            case .watch:
                return (results, fail(.unsupported), ninePathID(path))
            case .create(let name, let kind):
                if !NodeIPC.isValidName(name) { return (results, fail(.badName), ninePathID(path)) }
                if kind == .service { return (results, fail(.unsupported), ninePathID(path)) }
                let (f, _) = try link.walk(path)
                // Tcreate turns the fid into the new file, which is then clunked.
                defer { link.clunk(f) }
                guard case .rcreate(let q, _) = try link.call(.tcreate(fid: f, name: name, perm: kind == .directory ? DirMode.dir | 0o755 : 0o644,
                                                                      mode: kind == .directory ? OpenMode.read : OpenMode.write))
                else { return (results, fail(.io), ninePathID(path)) }
                path.append(name)
                results.append(.created(nodeQid(q)))
            case .remove:
                if path.isEmpty { return (results, fail(.denied), ninePathID(path)) }
                let (f, _) = try link.walk(path)
                _ = try link.call(.tremove(fid: f))
                path.removeLast()
                results.append(.removed)
            }
        } catch {
            switch error {
            case .link: return (results, fail(.io), ninePathID(path))
            case .remote(let text): return (results, fail(nodeError(text)), ninePathID(path))
            }
        }
        index += 1
    }
    return (results, nil, ninePathID(path))
}

/// The calls held for the session's programs, which threads answer.
let nineDeferral = IPCDeferral()

/// A batch that waits for the terminal (a read of dev/cons or dev/cpunote), held until a thread has its reply.
struct NineWait {
    var ops: [NodeIPC.Op]
    var open: Bool
    var node: UInt64
    var session: UInt64
    var txid: UInt32
}
/// Held during the request being served; `nineLaunchWaits` starts them when its token is parked.
nonisolated(unsafe) var nineWaits: [NineWait] = []

/// Whether `path` is one of the terminal's files a read of which waits.
func nineWaitsAt(_ path: [String]) -> Bool {
    guard path.count == 2, path[0].utf8.elementsEqual("dev".utf8) else { return false }
    return path[1].utf8.elementsEqual("cons".utf8) || path[1].utf8.elementsEqual("cpunote".utf8)
}

/// Whether a read in `ops` is of such a file.
func nineBatchWaits(_ ops: [NodeIPC.Op], from node: UInt64) -> Bool {
    var path = ninePath(node)
    for op in ops {
        switch op {
        case .walk(let names): path += names
        case .create(let name, _): path.append(name)
        case .remove: if !path.isEmpty { path.removeLast() }
        case .read: if nineWaitsAt(path) { return true }
        default: break
        }
    }
    return false
}

func nineReply(_ ops: [NodeIPC.Op], open: Bool, node: UInt64, link: NineLink) -> NodeIPC.Reply {
    let r = nineRun(link, ops, from: node)
    if open && r.failure == nil {
        guard let cap = try? IPCService.current?.mint(node: r.current) else {
            return NodeIPC.Reply(results: r.results, failure: NodeIPC.Failure(index: UInt32(ops.count), code: NodeIPC.NodeError.io.rawValue), node: nil)
        }
        return NodeIPC.Reply(results: r.results, failure: nil, node: cap)
    }
    return NodeIPC.Reply(results: r.results, failure: r.failure, node: nil)
}

/// The server's `ipcAfterServe`: each call held while serving gets a thread, now that its token is parked. The thread's exchanges wait for the
/// terminal as long as it takes; the serve thread goes on.
func nineLaunchWaits() {
    guard !nineWaits.isEmpty, let link = nineLink else { nineWaits = []; return }
    let held = nineWaits
    nineWaits = []
    for w in held {
        link.tableLock.lock(); link.workers += 1; link.tableLock.unlock()
        do throws(Status) {
            let started = try Thread.spawn {
                let reply = nineReply(w.ops, open: w.open, node: w.node, link: link)
                if let parked = nineDeferral.take(session: w.session, txid: w.txid),
                   let message = try? NodeIPC._reply_Node_batch(reply, to: parked.header) { try? parked.answer(message) }
                link.tableLock.lock(); link.workers -= 1; link.tableLock.unlock()
            }
            _ = started.release()
        } catch { link.tableLock.lock(); link.workers -= 1; link.tableLock.unlock() }
    }
}

/// The terminal's tree as Node, for the session's programs.
struct NineSession: NodeIPC.NodeHandler {
    mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
        guard let link = nineLink else { return NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.io.rawValue), node: nil) }
        let context = ipcCurrent
        if nineBatchWaits(ops, from: context.node), let header = nineDeferral.hold() {
            nineWaits.append(NineWait(ops: ops, open: open, node: context.node, session: context.session, txid: header.txid))
            return NodeIPC.Reply(results: [], failure: nil, node: nil)
        }
        link.lock.lock()
        defer { link.lock.unlock() }
        return nineReply(ops, open: open, node: context.node, link: link)
    }

    /// A ring on the node this channel is on, served as 9P reads and writes of the terminal's file (Ring.swift).
    mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) {
        guard let link = nineLink else { throw .io }
        let context = ipcCurrent
        try link.attachRing(bulk, session: context.session, node: context.node)
    }
    mutating func memory(executable: Bool) throws(NodeIPC.NodeError) -> NodeIPC.Memory { throw .unsupported }
    mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) { throw .unsupported }
    mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
        NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.unsupported.rawValue), node: nil, data: nil)
    }
    mutating func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Ahead { throw .unsupported }
    mutating func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Reply { throw .unsupported }
    mutating func clunk(_ fids: [UInt32]) throws(NodeIPC.NodeError) { throw .unsupported }
    mutating func clone(_ node: consuming Handle) { close(raw: node.release()) }
}
