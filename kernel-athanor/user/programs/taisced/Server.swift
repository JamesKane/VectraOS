// [BM] The data volume served as fs (FsIPC): a small server written directly over Taisce, one thread, one endpoint. A node is an inode:
// `ipcCurrent.node` is the inode number, so a session needs no table. Node's batch (walk, stat, readdir, read, write, create, remove, watch),
// the typed attributes, files' resize and sync, and directories' list, rename and sync are served; map, capability, whole listings, queries,
// live queries and indices answer `unsupported` (nothing on Athanor calls them yet). Every request that changes the volume ends with a
// commit before its reply, and watchers are told from Taisce's journal.
import Fs
import IPC
import Node
import Sys
import Taisce
import TaisceDisk

typealias Disk = FileSystem<DiskDevice>

/// The mounted volume and who watches what. Only the serving thread touches it.
final class Volume: @unchecked Sendable {
    var fs: Disk
    var seen: UInt64
    var watchers: [(session: UInt64, ino: UInt64)] = []
    init(_ fs: consuming Disk) {
        self.fs = fs
        seen = self.fs.nextSeq - 1
    }
}

nonisolated(unsafe) var volume: Volume? = nil

func nodeError(_ e: TaisceError) -> NodeIPC.NodeError {
    switch e {
    case .notFound: .notFound
    case .exists: .exists
    case .notDirectory: .notDirectory
    case .isDirectory: .isDirectory
    case .notEmpty: .notEmpty
    case .nameTooLong: .badName
    case .invalid, .diverged, .unsupportedVersion, .tooLarge: .invalid
    default: .io
    }
}

func fsError(_ e: TaisceError) -> FsIPC.FsError {
    switch e {
    case .notFound: .notFound
    case .exists: .exists
    case .notDirectory: .notDirectory
    case .isDirectory: .isDirectory
    case .notEmpty: .notEmpty
    case .nameTooLong: .badName
    case .invalid: .invalid
    case .noSpace: .noSpace
    case .readOnly: .readOnly
    case .tooLarge: .tooLarge
    default: .io
    }
}

func encodeAttribute(_ v: AttributeValue) -> (kind: UInt8, value: [UInt8]) {
    func le<T: FixedWidthInteger>(_ x: T) -> [UInt8] { withUnsafeBytes(of: x.littleEndian) { unsafe Array($0) } }
    let value: [UInt8]
    switch v {
    case .string(let b), .bytes(let b), .type(let b): value = b
    case .int64(let x), .time(let x): value = le(x)
    case .uint64(let x), .ref(let x): value = le(x)
    case .double(let d): value = le(d.bitPattern)
    case .bool(let b): value = [b ? 1 : 0]
    }
    return (v.kind.rawValue, value)
}

func decodeAttribute(_ kind: UInt8, _ b: [UInt8]) -> AttributeValue? {
    guard let kind = AttributeKind(rawValue: kind) else { return nil }
    func u64() -> UInt64? { b.count == 8 ? b.reversed().reduce(0) { $0 << 8 | UInt64($1) } : nil }
    switch kind {
    case .string: return .string(b)
    case .bytes: return .bytes(b)
    case .type: return .type(b)
    case .bool: return b.count == 1 ? .bool(b[0] != 0) : nil
    case .int64: return u64().map { .int64(Int64(bitPattern: $0)) }
    case .time: return u64().map { .time(Int64(bitPattern: $0)) }
    case .uint64: return u64().map { .uint64($0) }
    case .ref: return u64().map { .ref($0) }
    case .double: return u64().map { .double(Double(bitPattern: $0)) }
    }
}

/// `ino`'s attributes, only those named if `names` is given.
func attributesOf(_ v: Volume, _ ino: UInt64, only names: [String]? = nil) throws(TaisceError) -> [FsIPC.Attribute] {
    var out: [FsIPC.Attribute] = []
    for (name, _) in try v.fs.attributes(ino) {
        let text = String(decoding: name, as: UTF8.self)
        if let names {
            var wanted = false
            for n in names where NodeIPC.same(n, text) { wanted = true }
            if !wanted { continue }
        }
        guard let value = try v.fs.attribute(ino, name) else { continue }
        let (kind, bytes) = encodeAttribute(value)
        out.append(FsIPC.Attribute(name: text, kind: kind, value: bytes))
    }
    return out
}

func qidOf(_ ino: UInt64, _ inode: Inode) -> NodeIPC.Qid {
    NodeIPC.Qid(path: ino, version: UInt32(truncatingIfNeeded: inode.version), kind: inode.type == .directory ? .directory : .file)
}

func statOf(_ v: Volume, _ ino: UInt64, name given: String?, _ fields: UInt32) throws(TaisceError) -> NodeIPC.Stat {
    let inode = try v.fs.stat(ino)
    var name = given ?? ""
    if given == nil, ino != Disk.root, let first = try v.fs.firstName(ino) { name = String(decoding: first.name, as: UTF8.self) }
    var attributes: [NodeIPC.Attribute] = []
    if fields & NodeIPC.Fields.attributes != 0 {
        for a in try attributesOf(v, ino) { attributes.append(NodeIPC.Attribute(name: a.name, kind: a.kind, value: a.value)) }
    }
    return NodeIPC.Stat(qid: qidOf(ino, inode), name: name, size: fields & NodeIPC.Fields.size != 0 ? inode.size : 0,
                        modified: fields & NodeIPC.Fields.modified != 0 ? Int64(inode.mtime) : 0, attributes: attributes)
}

// MARK: Changes

/// What journal record `r` means to a watcher of `ino`, if anything.
func changeFor(_ r: JournalEntry, _ ino: UInt64) -> NodeIPC.Change? {
    let name = String(decoding: r.name, as: UTF8.self)
    if r.parent == ino && r.ino != ino {
        let kind: NodeIPC.ChangeKind =
            !r.reasons.isDisjoint(with: [.created, .linked]) ? .created
            : !r.reasons.isDisjoint(with: [.removed, .unlinked]) ? .removed : .modified
        return NodeIPC.Change(seq: r.seq, node: ino, kind: kind, name: name)
    }
    if r.ino == ino {
        return NodeIPC.Change(seq: r.seq, node: ino, kind: r.reasons.contains(.removed) ? .removed : .modified, name: name)
    }
    return nil
}

func send(_ c: NodeIPC.Change, to session: UInt64) {
    guard let connection = IPCService.current?.connection(for: session) else { return }
    do throws(IPCError<Never>) { try NodeIPC.NodeEventSender.sendChanged(c, on: connection) } catch {}
}

/// Commits what a request changed, then tells the watchers of what the journal now holds.
func committed(_ v: Volume) throws(TaisceError) {
    try v.fs.sync()
    guard !v.watchers.isEmpty, let records = try? v.fs.journal(after: v.seen), let last = records.last else {
        if let records = try? v.fs.journal(after: v.seen), let last = records.last { v.seen = last.seq }
        return
    }
    v.seen = last.seq
    for r in records {
        for w in v.watchers {
            if let c = changeFor(r, w.ino) { send(c, to: w.session) }
        }
    }
}

/// `session` watches `ino`, told of the journal after `since` (0: nothing). The sequence now.
func watch(_ v: Volume, _ session: UInt64, _ ino: UInt64, since: UInt64) -> UInt64 {
    var present = false
    for w in v.watchers where w.session == session && w.ino == ino { present = true }
    if !present { v.watchers.append((session, ino)) }
    let now = v.fs.nextSeq - 1
    guard since > 0, since < now else { return now }
    if let records = try? v.fs.journal(after: since), records.first?.seq == since + 1 {
        for r in records where r.seq <= v.seen {
            if let c = changeFor(r, ino) { send(c, to: session) }
        }
    } else {
        send(NodeIPC.Change(seq: now, node: ino, kind: .overflow, name: ""), to: session)
    }
    return now
}

func sessionEnded(_ session: UInt64) {
    guard let v = volume else { return }
    var i = 0
    while i < v.watchers.count { if v.watchers[i].session == session { v.watchers.remove(at: i) } else { i += 1 } }
}

// MARK: Node

/// Runs `ops` from inode `start`: the results, the first failure and the inode the batch ended at.
func run(_ v: Volume, _ ops: [NodeIPC.Op], from start: UInt64) -> (results: [NodeIPC.Outcome], failure: NodeIPC.Failure?, current: UInt64) {
    var results: [NodeIPC.Outcome] = []
    var current = start
    var index: UInt32 = 0
    var changed = false
    func fail(_ e: NodeIPC.NodeError) -> NodeIPC.Failure { NodeIPC.Failure(index: index, code: e.rawValue) }
    if ops.count > NodeIPC.maxOps { return ([], NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.tooManyOps.rawValue), current) }
    do throws(TaisceError) {
        for op in ops {
            switch op {
            case .walk(let names):
                if names.count > NodeIPC.maxWalk { return (results, fail(.tooManyNames), current) }
                var walked: [NodeIPC.Qid] = []
                var ino = current
                for name in names {
                    if !NodeIPC.isValidName(name) { return (results, fail(.badName), current) }
                    ino = try v.fs.lookup(ino, Array(name.utf8))
                    walked.append(qidOf(ino, try v.fs.stat(ino)))
                }
                current = ino
                results.append(.walked(walked))
            case .stat(let fields):
                results.append(.stat(try statOf(v, current, name: nil, fields)))
            case .readdir(let cursor, let max, let fields):
                let rows = try v.fs.list(current, after: cursor == 0 ? nil : cursor - 1, limit: Int(max))
                var entries: [NodeIPC.Stat] = []
                var next = cursor
                var i = 0
                while i < rows.count, entries.count < Int(max) {
                    let (entry, cookie) = rows[i]
                    entries.append(try statOf(v, entry.ino, name: String(decoding: entry.name, as: UTF8.self), fields))
                    next = cookie + 1
                    i += 1
                }
                results.append(.dir(NodeIPC.DirBatch(entries: entries, next: next, done: rows.count < Int(max))))
            case .read(let offset, let max):
                results.append(.data(try v.fs.read(current, offset: offset, count: Swift.min(Int(max), NodeIPC.maxIO))))
            case .write(let offset, let data):
                if data.count > NodeIPC.maxIO { return (results, fail(.invalid), current) }
                try v.fs.write(current, offset: offset, data, now: Clock.now())
                changed = true
                results.append(.wrote(UInt32(data.count)))
            case .watch(let since):
                results.append(.watching(watch(v, ipcCurrent.session, current, since: since)))
            case .create(let name, let kind):
                if !NodeIPC.isValidName(name) { return (results, fail(.badName), current) }
                let type: NodeType
                switch kind {
                case .file: type = .file
                case .directory: type = .directory
                case .service: return (results, fail(.unsupported), current)
                }
                let ino = try v.fs.create(current, Array(name.utf8), type, mode: type == .file ? 0o644 : 0o755, now: Clock.now())
                changed = true
                current = ino
                results.append(.created(qidOf(ino, try v.fs.stat(ino))))
            case .remove:
                if current == Disk.root { return (results, fail(.denied), current) }
                guard let there = try v.fs.firstName(current) else { return (results, fail(.notFound), current) }
                if try v.fs.stat(current).type == .directory { try v.fs.rmdir(there.dir, there.name, now: Clock.now()) } else { try v.fs.unlink(there.dir, there.name, now: Clock.now()) }
                changed = true
                results.append(.removed)
            }
            index += 1
        }
        if changed { try committed(v) }
    } catch {
        if changed { try? committed(v) }
        return (results, fail(nodeError(error)), current)
    }
    return (results, nil, current)
}

/// Node's methods over the volume, shared by files and directories.
protocol FsNodeMethods: NodeIPC.NodeHandler {}

extension FsNodeMethods {
    mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
        guard let v = volume else { return NodeIPC.Reply(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.io.rawValue), node: nil) }
        let r = run(v, ops, from: ipcCurrent.node)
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

    mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) {
        guard let v = volume else { throw .io }
        let ino = ipcCurrent.node
        do throws(TaisceError) {
            if let size = change.size { try v.fs.truncate(ino, size: size, now: Clock.now()) }
            if let name = change.name {
                guard NodeIPC.isValidName(name), ino != Disk.root, let there = try v.fs.firstName(ino) else { throw .invalid }
                try v.fs.rename(there.dir, there.name, there.dir, Array(name.utf8), now: Clock.now())
            }
            try committed(v)
        } catch { throw nodeError(error) }
    }

    mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
        NodeIPC.Ahead(results: [], failure: NodeIPC.Failure(index: 0, code: NodeIPC.NodeError.unsupported.rawValue), node: nil, data: nil)
    }
    mutating func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Ahead { throw .unsupported }
    mutating func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Reply { throw .unsupported }
    mutating func clunk(_ fids: [UInt32]) throws(NodeIPC.NodeError) { throw .unsupported }
    mutating func clone(_ node: consuming Handle) { close(raw: node.release()) }
}

/// The typed attributes of the node a request came on.
func fsGetAttribute(_ name: String) throws(FsIPC.FsError) -> FsIPC.Attribute {
    guard let v = volume else { throw .io }
    do throws(TaisceError) {
        guard let value = try v.fs.attribute(ipcCurrent.node, Array(name.utf8)) else { throw .notFound }
        let (kind, bytes) = encodeAttribute(value)
        return FsIPC.Attribute(name: name, kind: kind, value: bytes)
    } catch { throw fsError(error) }
}

func fsSetAttribute(_ a: FsIPC.Attribute) throws(FsIPC.FsError) {
    guard let v = volume else { throw .io }
    guard let value = decodeAttribute(a.kind, a.value) else { throw .invalid }
    do throws(TaisceError) {
        try v.fs.setAttribute(ipcCurrent.node, Array(a.name.utf8), value, now: Clock.now())
        try committed(v)
    } catch { throw fsError(error) }
}

func fsRemoveAttribute(_ name: String) throws(FsIPC.FsError) {
    guard let v = volume else { throw .io }
    do throws(TaisceError) {
        guard try v.fs.removeAttribute(ipcCurrent.node, Array(name.utf8), now: Clock.now()) else { throw .notFound }
        try committed(v)
    } catch { throw fsError(error) }
}

func syncVolume() throws(FsIPC.FsError) {
    guard let v = volume else { throw .io }
    do throws(TaisceError) { try v.fs.sync() } catch { throw fsError(error) }
}

struct FsFileSession: FsIPC.FileHandler, FsNodeMethods {
    func getAttribute(_ name: String) throws(FsIPC.FsError) -> FsIPC.Attribute { try fsGetAttribute(name) }
    func setAttribute(_ attribute: FsIPC.Attribute) throws(FsIPC.FsError) { try fsSetAttribute(attribute) }
    func removeAttribute(_ name: String) throws(FsIPC.FsError) { try fsRemoveAttribute(name) }
    func resize(_ size: UInt64) throws(FsIPC.FsError) {
        guard let v = volume else { throw .io }
        do throws(TaisceError) { try v.fs.truncate(ipcCurrent.node, size: size, now: Clock.now()); try committed(v) } catch { throw fsError(error) }
    }
    func sync() throws(FsIPC.FsError) { try syncVolume() }
    func map() throws(FsIPC.FsError) -> FsIPC.FileMap { throw .unsupported }
    func capability(writable: Bool) throws(FsIPC.FsError) -> Handle { throw .unsupported }
}

struct FsDirectorySession: FsIPC.DirectoryHandler, FsNodeMethods {
    func getAttribute(_ name: String) throws(FsIPC.FsError) -> FsIPC.Attribute { try fsGetAttribute(name) }
    func setAttribute(_ attribute: FsIPC.Attribute) throws(FsIPC.FsError) { try fsSetAttribute(attribute) }
    func removeAttribute(_ name: String) throws(FsIPC.FsError) { try fsRemoveAttribute(name) }
    func list(cursor: UInt64, max: UInt32, attributes: [String]) throws(FsIPC.FsError) -> FsIPC.Listing {
        guard let v = volume else { throw .io }
        do throws(TaisceError) {
            let rows = try v.fs.list(ipcCurrent.node, after: cursor == 0 ? nil : cursor - 1, limit: Int(max))
            var entries: [FsIPC.Entry] = []
            var next = cursor
            var i = 0
            while i < rows.count, entries.count < Int(max) {
                let (entry, cookie) = rows[i]
                let inode = try v.fs.stat(entry.ino)
                entries.append(FsIPC.Entry(name: String(decoding: entry.name, as: UTF8.self), node: entry.ino, kind: entry.type.rawValue,
                                           size: inode.size, modified: Int64(inode.mtime), attributes: try attributesOf(v, entry.ino, only: attributes)))
                next = cookie + 1
                i += 1
            }
            return FsIPC.Listing(entries: entries, next: next, done: rows.count < Int(max))
        } catch { throw fsError(error) }
    }
    func wholeListing(attributes: [String]) throws(FsIPC.FsError) -> Handle { throw .unsupported }
    func rename(_ from: String, to: String) throws(FsIPC.FsError) {
        guard let v = volume else { throw .io }
        guard NodeIPC.isValidName(from), NodeIPC.isValidName(to) else { throw .badName }
        do throws(TaisceError) {
            try v.fs.rename(ipcCurrent.node, Array(from.utf8), ipcCurrent.node, Array(to.utf8), now: Clock.now())
            try committed(v)
        } catch { throw fsError(error) }
    }
    func query(_ text: String, scan: Bool) throws(FsIPC.FsError) -> [FsIPC.Match] { throw .unsupported }
    func live(_ text: String, scan: Bool) throws(FsIPC.FsError) -> Handle { throw .unsupported }
    func declareIndex(_ name: String, kind: UInt8, caseless: Bool) throws(FsIPC.FsError) { throw .unsupported }
    func indices() -> [FsIPC.IndexInfo] { [] }
    func sync() throws(FsIPC.FsError) { try syncVolume() }
}

/// One endpoint, two protocols: the inode a session is bound to says which.
struct FsRouter: IPCServing, ~Copyable {
    var connection = IPCServerConnection()
    var directory = FsIPC.DirectoryServer(impl: FsDirectorySession())
    var file = FsIPC.FileServer(impl: FsFileSession())

    mutating func handle(_ message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>) {
        var isDirectory = true
        if let v = volume, let inode = try? v.fs.stat(ipcCurrent.node) { isDirectory = inode.type == .directory }
        if isDirectory { try directory.handle(message, token: token, region: region) } else { try file.handle(message, token: token, region: region) }
    }
}

/// Serves the volume on `endpoint` until the program is killed.
func serveVolume(_ fs: consuming Disk, endpoint: consuming Handle) throws(Status) {
    volume = Volume(fs)
    let service = IPCService(endpoint: endpoint, rootNode: Disk.root)
    ipcOnGone = { session, _ in if session != 0 { sessionEnded(session) } }
    var router = FsRouter()
    try service.serve(&router)
}
