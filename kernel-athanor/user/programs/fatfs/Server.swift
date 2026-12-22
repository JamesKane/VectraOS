// [BM] A FAT32 volume served as Node (fatfs(4)): Fat32's Volume over a disk's partition. One thread serves every session, so the volume has no
// lock; a batch that writes ends with the volume synced (marked clean, FSInfo current). A node is a directory or a file named by where its entry is
// (the directory's first cluster and the entry's index): one FatNode for each that is open or has been walked to, shared by every session on it, so
// that one session's write shows in another's size. `ipcCurrent.node` is the FatNode's `id`.
import Fat32
import Fat32Disk
import IPC
import Node
import Sys

final class FatNode {
    let id: UInt64
    var entry: Entry
    let parent: FatNode?
    var gone = false
    /// The root's `status` (not a file of the volume): the free space and the cluster size, as text.
    var isStatus = false

    init(_ id: UInt64, _ entry: Entry, parent: FatNode?) {
        self.id = id
        self.entry = entry
        self.parent = parent
    }

    var qid: NodeIPC.Qid { Self.qid(entry) }

    /// A directory is named by its first cluster, a file by where its entry is.
    static func qid(_ entry: Entry) -> NodeIPC.Qid {
        let path: UInt64 =
            entry.isDirectory ? UInt64(entry.firstCluster) | 1 << 56
            : 2 << 56 | UInt64(entry.dir) << 20 | UInt64(entry.slot)
        return NodeIPC.Qid(path: path, version: UInt32(entry.modified.date) << 16 | UInt32(entry.modified.time),
                           kind: entry.isDirectory ? .directory : .file)
    }
}

func sameBytes(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.elementsEqual(b) }

func nodeError(_ e: FatError) -> NodeIPC.NodeError {
    switch e {
    case .notFound: .notFound
    case .exists: .exists
    case .notDirectory: .notDirectory
    case .isDirectory: .isDirectory
    case .notEmpty: .notEmpty
    case .badName: .badName
    case .readOnly: .denied
    case .tooBig: .invalid
    case .noSpace, .io, .corrupt, .notFat32, .tooSmall: .io
    }
}

final class FatService: @unchecked Sendable {
    var volume: Volume<NodeFatDevice>
    let writable: Bool
    var nodes: [FatNode] = []
    var root: FatNode!
    var nextID: UInt64 = 2

    init(_ volume: consuming Volume<NodeFatDevice>, writable: Bool) {
        self.volume = volume
        self.writable = writable
        let r = FatNode(1, self.volume.root, parent: nil)
        root = r
        nodes.append(r)
    }

    static func now() -> FatTime { FatTime(unixNanoseconds: Clock.realtime()) }

    func node(_ id: UInt64) -> FatNode? {
        if id == Self.statusID { return statusNode }
        for n in nodes where n.id == id && !n.gone { return n }
        return nil
    }

    /// The node for `entry`, found in `parent`: the one already made for it, or a new one.
    func intern(_ entry: Entry, in parent: FatNode) -> FatNode {
        for n in nodes where !n.gone && n.entry.dir == entry.dir && n.entry.slot == entry.slot { return n }
        let n = FatNode(nextID, entry, parent: parent)
        nextID += 1
        nodes.append(n)
        return n
    }

    func forget(_ node: FatNode) {
        node.gone = true
        nodes.removeAll { $0.gone }
    }

    func live(_ node: FatNode) throws(NodeIPC.NodeError) -> FatNode {
        guard !node.gone else { throw .notFound }
        return node
    }

    /// Its connections name it so; it is not among `nodes`.
    static let statusID: UInt64 = 1 << 40
    static let statusQid = NodeIPC.Qid(path: 3 << 56, version: 0, kind: .file)
    lazy var statusNode: FatNode = {
        let n = FatNode(Self.statusID, volume.root, parent: root)
        n.isStatus = true
        return n
    }()

    /// `clusters N size S` and `free F of T bytes`, as the update reads them.
    func statusText() throws(NodeIPC.NodeError) -> [UInt8] {
        let free: UInt64
        do throws(FatError) { free = try volume.freeBytes() } catch { throw nodeError(error) }
        let size = UInt64(volume.clusterBytes), clusters = UInt64(volume.clusterCount)
        return Array(("clusters " + String(clusters) + " size " + String(size) + "\nfree " + String(free) + " of " + String(clusters * size) + " bytes\n").utf8)
    }

    func walk(_ names: [String], from start: FatNode) throws(NodeIPC.NodeError) -> ([NodeIPC.Qid], FatNode) {
        guard names.count <= NodeIPC.maxWalk else { throw .tooManyNames }
        var at = try live(start)
        var qids: [NodeIPC.Qid] = []
        for name in names {
            guard NodeIPC.isValidName(name) else { throw .badName }
            guard at.entry.isDirectory, !at.isStatus else { throw .notDirectory }
            let found: Entry?
            do throws(FatError) { found = try volume.lookup(at.entry, Array(name.utf8)) } catch { throw nodeError(error) }
            guard let found else {
                if at === root, name == "status" { at = statusNode; qids.append(Self.statusQid); continue }
                throw .notFound
            }
            at = intern(found, in: at)
            qids.append(at.qid)
        }
        return (qids, at)
    }

    static func stat(_ e: Entry, qid: NodeIPC.Qid, _ fields: UInt32) -> NodeIPC.Stat {
        NodeIPC.Stat(qid: qid, name: e.isRoot ? "" : String(decoding: e.name, as: UTF8.self),
                     size: fields & NodeIPC.Fields.size != 0 ? UInt64(e.size) : 0,
                     modified: fields & NodeIPC.Fields.modified != 0 ? e.modified.unixNanoseconds() : 0, attributes: [])
    }

    func readdir(_ node: FatNode, cursor: UInt64, max: UInt32, fields: UInt32) throws(NodeIPC.NodeError) -> NodeIPC.DirBatch {
        let n = try live(node)
        guard n.entry.isDirectory, !n.isStatus else { throw .notDirectory }
        let all: [Entry]
        do throws(FatError) { all = try volume.list(n.entry) } catch { throw nodeError(error) }
        var out: [NodeIPC.Stat] = []
        var i = Int(clamping: cursor)
        var bytes = 0
        while i < all.count, out.count < Swift.max(1, Swift.min(Int(max), 256)), bytes < 32_768 {
            let e = all[i]
            let s = Self.stat(e, qid: FatNode.qid(e), fields)
            bytes += 64 + s.name.utf8.count
            out.append(s)
            i += 1
        }
        return NodeIPC.DirBatch(entries: out, next: UInt64(i), done: i >= all.count)
    }

    func read(_ node: FatNode, offset: UInt64, max: UInt32) throws(NodeIPC.NodeError) -> [UInt8] {
        let n = try live(node)
        if n.isStatus {
            let text = try statusText()
            return offset >= UInt64(text.count) ? [] : Array(text[Int(offset)..<Swift.min(text.count, Int(offset) + Int(max))])
        }
        guard !n.entry.isDirectory else { throw .isDirectory }
        do throws(FatError) { return try volume.read(&n.entry, offset: offset, count: Swift.min(Int(max), NodeIPC.maxIO)) } catch { throw nodeError(error) }
    }

    func write(_ node: FatNode, offset: UInt64, _ data: [UInt8]) throws(NodeIPC.NodeError) -> UInt32 {
        let n = try live(node)
        guard !n.isStatus else { throw .denied }
        guard writable else { throw .denied }
        guard !n.entry.isDirectory else { throw .isDirectory }
        guard data.count <= NodeIPC.maxIO else { throw .invalid }
        do throws(FatError) { try volume.write(&n.entry, offset: offset, data, now: Self.now()) } catch { throw nodeError(error) }
        return UInt32(data.count)
    }

    func create(in node: FatNode, _ name: String, kind: NodeIPC.NodeKind) throws(NodeIPC.NodeError) -> FatNode {
        let dir = try live(node)
        guard !dir.isStatus else { throw .denied }
        guard writable else { throw .denied }
        guard NodeIPC.isValidName(name) else { throw .badName }
        guard dir.entry.isDirectory else { throw .notDirectory }
        guard kind != .service else { throw .unsupported }
        do throws(FatError) {
            let e = try volume.create(dir.entry, Array(name.utf8), directory: kind == .directory, now: Self.now())
            return intern(e, in: dir)
        } catch { throw nodeError(error) }
    }

    func remove(_ node: FatNode) throws(NodeIPC.NodeError) {
        let n = try live(node)
        guard !n.isStatus else { throw .denied }
        guard writable else { throw .denied }
        guard n.parent != nil else { throw .denied }
        do throws(FatError) { try volume.remove(n.entry) } catch { throw nodeError(error) }
        forget(n)
    }

    func wstat(_ node: FatNode, _ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) {
        let n = try live(node)
        guard !n.isStatus else { throw .denied }
        guard writable else { throw .denied }
        if let name = change.name, !NodeIPC.isValidName(name) { throw .badName }
        if change.name != nil || change.modified != nil { guard n.parent != nil else { throw .denied } }
        if change.size != nil { guard !n.entry.isDirectory else { throw .isDirectory } }
        do throws(FatError) {
            if let size = change.size { try volume.resize(&n.entry, to: size, now: Self.now()) }
            if let name = change.name, !sameBytes(Array(name.utf8), n.entry.name) { try volume.rename(&n.entry, to: Array(name.utf8), now: Self.now()) }
            if let modified = change.modified { try volume.setModified(&n.entry, FatTime(unixNanoseconds: modified)) }
        } catch { throw nodeError(error) }
    }

    /// A batch that wrote is ended with the volume synced.
    func settle() throws(NodeIPC.NodeError) {
        guard writable else { return }
        do throws(FatError) { try volume.sync() } catch { throw nodeError(error) }
    }
}

nonisolated(unsafe) var service: FatService? = nil

struct FatSession: NodeIPC.NodeHandler {
    func failed(_ results: [NodeIPC.Outcome], _ index: Int, _ error: NodeIPC.NodeError) -> NodeIPC.Reply {
        NodeIPC.Reply(results: results, failure: NodeIPC.Failure(index: UInt32(index), code: error.rawValue), node: nil)
    }

    mutating func batch(_ ops: [NodeIPC.Op], open: Bool) -> NodeIPC.Reply {
        guard let s = service, let start = s.node(ipcCurrent.node) else { return failed([], 0, .io) }
        var results: [NodeIPC.Outcome] = []
        guard ops.count <= NodeIPC.maxOps else { return failed(results, 0, .tooManyOps) }
        var at = start
        var wrote = false
        var index = 0
        while index < ops.count {
            do throws(NodeIPC.NodeError) {
                switch ops[index] {
                case .walk(let names):
                    let (qids, end) = try s.walk(names, from: at)
                    results.append(.walked(qids))
                    at = end
                case .stat(let fields):
                    let n = try s.live(at)
                    if n.isStatus {
                        results.append(.stat(NodeIPC.Stat(qid: FatService.statusQid, name: "status", size: UInt64(try s.statusText().count), modified: 0, attributes: [])))
                    } else {
                        results.append(.stat(FatService.stat(n.entry, qid: n.qid, fields)))
                    }
                case .readdir(let cursor, let max, let fields):
                    results.append(.dir(try s.readdir(at, cursor: cursor, max: max, fields: fields)))
                case .read(let offset, let max):
                    results.append(.data(try s.read(at, offset: offset, max: max)))
                case .write(let offset, let data):
                    wrote = true
                    results.append(.wrote(try s.write(at, offset: offset, data)))
                case .watch:
                    throw .unsupported
                case .create(let name, let kind):
                    wrote = true
                    at = try s.create(in: at, name, kind: kind)
                    results.append(.created(at.qid))
                case .remove:
                    wrote = true
                    try s.remove(at)
                    results.append(.removed)
                }
            } catch {
                if wrote { _ = try? s.settle() }
                return failed(results, index, error)
            }
            index += 1
        }
        if wrote {
            do throws(NodeIPC.NodeError) { try s.settle() } catch { return failed(results, ops.count - 1, error) }
        }
        guard open else { return NodeIPC.Reply(results: results, failure: nil, node: nil) }
        guard let n = try? s.live(at), let cap = try? IPCService.current?.mint(node: n.id) else { return failed(results, ops.count, .io) }
        return NodeIPC.Reply(results: results, failure: nil, node: cap)
    }

    mutating func attach(_ bulk: consuming NodeIPC.Bulk) throws(NodeIPC.NodeError) { throw .unsupported }
    mutating func memory(executable: Bool) throws(NodeIPC.NodeError) -> NodeIPC.Memory { throw .unsupported }

    mutating func wstat(_ change: NodeIPC.Wstat) throws(NodeIPC.NodeError) {
        guard let s = service, let n = s.node(ipcCurrent.node) else { throw .io }
        try s.wstat(n, change)
        try s.settle()
    }

    mutating func openAhead(_ ops: [NodeIPC.Op], max: UInt32) -> NodeIPC.Ahead {
        NodeIPC.Ahead(batch(ops, open: true))                                                // no bytes come ahead
    }
    mutating func openFid(_ ops: [NodeIPC.Op], fid: UInt32, ahead: UInt32, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Ahead { throw .unsupported }
    mutating func fidBatch(_ fid: UInt32, _ ops: [NodeIPC.Op], open: Bool, clunk: [UInt32]) throws(NodeIPC.NodeError) -> NodeIPC.Reply { throw .unsupported }
    mutating func clunk(_ fids: [UInt32]) throws(NodeIPC.NodeError) { throw .unsupported }
    mutating func clone(_ node: consuming Handle) { close(raw: node.release()) }
}
