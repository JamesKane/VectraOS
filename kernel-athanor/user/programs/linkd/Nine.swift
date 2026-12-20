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

/// The terminal's side of the link: bytes in, whole messages out.
final class NineLink: @unchecked Sendable {
    let console: VirtioConsole
    let lock = Lock()
    var buffer: [UInt8] = []
    var nextTag: UInt16 = 1
    var nextFid: UInt32 = 1
    var msize: UInt32 = 16384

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

    /// One exchange: the T-message sent, the reply with its tag read (a link carries one at a time here). An Rerror throws its text.
    func call(_ fcall: Fcall) throws(NineError) -> Fcall {
        var tag = NineP.noTag
        if fcall.type != FcallType.tversion { tag = nextTag; nextTag = nextTag == 0xfffe ? 1 : nextTag + 1 }
        guard let bytes = Message(tag: tag, fcall).encode() else { throw .link }
        var sent = 0                                                                  // the console takes 4096 bytes at a time; the link is a byte stream
        while sent < bytes.count {
            let n = min(4096, bytes.count - sent)
            do throws(Status) { try console.send(Array(bytes[sent..<(sent + n)])) } catch { throw .link }
            sent += n
        }
        while true {
            if buffer.count >= 4, let size = Message.size(Array(buffer.prefix(4))) {
                if size > Int(msize) + 64 { throw .link }
                if buffer.count >= size {
                    let whole = Array(buffer.prefix(size))
                    buffer.removeFirst(size)
                    guard let m = Message.decode(whole) else { throw .link }
                    if m.tag != tag { continue }
                    if case .rerror(let text) = m.fcall { throw .remote(text) }
                    return m.fcall
                }
            }
            fill()
        }
    }

    func fid() -> UInt32 { defer { nextFid += 1 }; return nextFid }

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
nonisolated(unsafe) var nineLink: NineLink?

func ninePathID(_ path: [String]) -> UInt64 {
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
    var path = Int(start) < ninePaths.count ? ninePaths[Int(start)] : []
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
                guard case .rread(let data) = try link.call(.tread(fid: f, offset: offset, count: UInt32(min(Int(max), link.maxData)))) else { return (results, fail(.io), ninePathID(path)) }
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

/// The terminal's tree as Node, for the session's programs.
struct NineSession: NodeIPC.NodeHandler {
    mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
        guard let link = nineLink else { return NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.io.rawValue), node: nil) }
        link.lock.lock()
        defer { link.lock.unlock() }
        let r = nineRun(link, ops, from: ipcCurrent.node)
        if open && r.failure == nil {
            guard let cap = try? IPCService.current?.mint(node: r.current) else {
                return NodeIPC.Reply(results: r.results, failure: NodeIPC.Failure(index: UInt32(ops.count), code: NodeIPC.NodeError.io.rawValue), node: nil)
            }
            return NodeIPC.Reply(results: r.results, failure: nil, node: cap)
        }
        return NodeIPC.Reply(results: r.results, failure: r.failure, node: nil)
    }

    mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) { throw .unsupported }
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
