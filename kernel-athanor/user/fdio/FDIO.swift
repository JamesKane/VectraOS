// [BM] File access over Node: a namespace (a table of mounts, each a handle that attaches to a Node service: a node capability or a
// service's endpoint) and file descriptors over it. A path is resolved by its longest mount prefix; what lies above the mounts is a
// directory made of their names. A file is opened as a fid on the mount's session (`openFid`) and read with `fidBatch`; reads of one
// descriptor are sequential. Descriptors 0 to 2 are the console: written by `Log`, read as empty.

import IPC
import Node

public enum FSError: Error {
    case notFound, notDirectory, isDirectory, badDescriptor, io, noMount
}

/// A mount: where it is in the namespace, and the session its operations go on.
public final class Mount {
    public let path: [String]
    public let handle: UInt64
    var client: NodeIPC.NodeClient
    var nextFid: UInt32 = 1

    init(path: [String], handle: consuming Handle) throws(Status) {
        let raw = handle.raw
        let session = try IPCSession.attach(to: handle)
        client = NodeIPC.NodeClient(session: session)
        self.path = path
        self.handle = raw
        _ = handle.release()                                                    // the table keeps it, so it can be passed on
    }
}

final class OpenFile {
    let mount: Mount
    let fid: UInt32
    var offset: UInt64 = 0
    let directory: Bool
    /// A service with no fids (a volume): the file is named by its path below the mount, and each read walks to it.
    var path: [String]? = nil
    /// Its names below the mount and its qid when opened: what a channel of its own is checked against.
    var names: [String] = []
    var qid: NodeIPC.Qid? = nil
    /// A long sequential read's channel of its own, on a ring (D103); `triedRing` once one was tried, so it is tried once.
    var bulk: NodeFile? = nil
    var triedRing = false
    init(mount: Mount, fid: UInt32, directory: Bool) { self.mount = mount; self.fid = fid; self.directory = directory }
}

public enum FS {
    nonisolated(unsafe) public static var mounts: [Mount] = []
    nonisolated(unsafe) static var files: [OpenFile?] = []

    /// Mounts `handle` at the absolute `path`.
    public static func mount(_ path: String, _ handle: consuming Handle) throws(Status) {
        mounts.append(try Mount(path: NodeIPC.resolved(NodeIPC.names(path)), handle: handle))
    }

    static func hasPrefix(_ names: [String], _ prefix: [String]) -> Bool {
        guard prefix.count <= names.count else { return false }
        var i = 0
        while i < prefix.count { if !NodeIPC.same(names[i], prefix[i]) { return false }; i += 1 }
        return true
    }

    /// The mount that holds `names`, and the names below it.
    static func resolve(_ names: [String]) -> (mount: Mount, rest: [String])? {
        var best: Mount? = nil
        for m in mounts where hasPrefix(names, m.path) { if best == nil || m.path.count > best!.path.count { best = m } }
        guard let m = best else { return nil }
        return (m, Array(names[m.path.count...]))
    }

    /// The names the mounts make directly under `names` (a directory above them).
    static func synthetic(_ names: [String]) -> [String]? {
        var out: [String] = []
        var found = false
        for m in mounts where m.path.count > names.count && hasPrefix(m.path, names) {
            found = true
            let next = m.path[names.count]
            var seen = false
            for o in out where NodeIPC.same(o, next) { seen = true }
            if !seen { out.append(next) }
        }
        return found ? out : nil
    }

    static func failure(_ e: IPCError<NodeIPC.NodeError>) -> FSError {
        if case .remote(let r) = e {
            switch r {
            case .notFound: return .notFound
            case .notDirectory: return .notDirectory
            case .isDirectory: return .isDirectory
            default: return .io
            }
        }
        return .io
    }

    static func failure(_ f: NodeIPC.Failure) -> FSError {
        switch f.error {
        case .notFound: return .notFound
        case .notDirectory: return .notDirectory
        case .isDirectory: return .isDirectory
        default: return .io
        }
    }

    /// Opens `path` (absolute) for reading: a descriptor from 3 up.
    public static func open(_ path: String) throws(FSError) -> Int32 {
        let names = NodeIPC.resolved(NodeIPC.names(path))
        guard let (mount, rest) = resolve(names) else {
            if synthetic(names) != nil { return take(OpenFile(mount: mounts[0], fid: 0, directory: true)) }
            throw .notFound
        }
        let fid = mount.nextFid
        mount.nextFid += 1
        let ops: [NodeIPC.Op] = rest.isEmpty ? [.stat(fields: 0)] : [.walk(names: rest), .stat(fields: 0)]
        let a: NodeIPC.Ahead
        do throws(IPCError<NodeIPC.NodeError>) { a = try mount.client.openFid(ops, fid: fid, ahead: 0, clunk: []) } catch {
            if case .remote(let r) = error, r == .unsupported { return try openByPath(mount, rest) }
            throw failure(error)
        }
        if let f = a.failure { throw failure(f) }
        guard case .stat(let st) = a.results[a.results.count - 1] else { throw .io }
        let file = OpenFile(mount: mount, fid: fid, directory: st.qid.kind == .directory)
        file.names = rest
        file.qid = st.qid
        return take(file)
    }

    /// A file of a service that has no fids: opened by walking to it, and read the same way.
    static func openByPath(_ mount: Mount, _ rest: [String]) throws(FSError) -> Int32 {
        let r: NodeIPC.Reply
        do throws(IPCError<Never>) { r = try mount.client.batch((rest.isEmpty ? [] : [.walk(names: rest)]) + [.stat(fields: 0)], open: false) } catch { throw .io }
        if let f = r.failure { throw failure(f) }
        guard case .stat(let st) = r.results[r.results.count - 1] else { throw .io }
        let file = OpenFile(mount: mount, fid: 0, directory: st.qid.kind == .directory)
        file.path = rest
        file.names = rest
        file.qid = st.qid
        return take(file)
    }

    static func take(_ file: OpenFile) -> Int32 {
        var i = 0
        while i < files.count, files[i] != nil { i += 1 }
        if i == files.count { files.append(nil) }
        files[i] = file
        return Int32(i + 3)
    }

    /// The next bytes of `fd` (at most `max`); empty at the end.
    public static func read(_ fd: Int32, max: Int) throws(FSError) -> [UInt8] {
        guard fd >= 3, Int(fd) - 3 < files.count, let f = files[Int(fd) - 3] else { throw .badDescriptor }
        if f.directory { throw .isDirectory }
        if var file = f.bulk.take() {
            let d: [UInt8]
            do throws(IPCError<NodeIPC.NodeError>) { d = try file.read(offset: f.offset, max: Swift.min(max, NodeFile.preferredIO)) } catch {
                f.bulk = consume file
                throw failure(error)
            }
            f.bulk = consume file
            f.offset += UInt64(d.count)
            return d
        }
        let r: NodeIPC.Reply
        let want = UInt32(Swift.min(max, NodeIPC.maxIO))
        if let path = f.path {
            do throws(IPCError<Never>) { r = try f.mount.client.batch((path.isEmpty ? [] : [.walk(names: path)]) + [.read(offset: f.offset, max: want)], open: false) } catch { throw .io }
        } else {
            do throws(IPCError<NodeIPC.NodeError>) {
                r = try f.mount.client.fidBatch(f.fid, [.read(offset: f.offset, max: want)], open: false, clunk: [])
            } catch { throw failure(error) }
        }
        if let fail = r.failure { throw failure(fail) }
        guard case .data(let d) = r.results[r.results.count - 1] else { throw .io }
        f.offset += UInt64(d.count)
        // Reads that each got all they asked for, two messages' worth from the start: the reader moves the file in bulk, so the rest goes on a
        // channel of its own with a ring (a fid is on the mount's one session, and a ring attaches to a session's node), if there is more.
        if !f.triedRing, d.count == Int(want), f.offset >= UInt64(2 * NodeIPC.maxIO) {
            f.triedRing = true
            f.bulk = ringChannel(f)
        }
        return d
    }

    /// A channel of its own on `f`'s file, its ring attached, or nil (it stays on its fid): the node its names reach now must be the file
    /// opened (its qid), and hold more than has been read, and its server must attach a ring. A stream, a file replaced since, or a server
    /// without rings stays where it is, so the reads that follow see what they would have.
    static func ringChannel(_ f: OpenFile) -> NodeFile? {
        guard let qid = f.qid, qid.kind == .file, let cap = try? f.mount.client.capability(joinedNames(f.names)),
              var client = try? NodeIPC.NodeClient(capability: cap) else { return nil }
        guard let st = try? client.stat(fields: NodeIPC.Fields.size), st.qid == qid, st.size > f.offset else { return nil }
        var file = NodeFile(client)
        if !file.attachRing(moved: f.offset) { return nil }
        return .some(file)
    }

    /// Whether descriptor `fd`'s reads go on a ring now.
    public static func onRing(_ fd: Int32) -> Bool {
        guard fd >= 3, Int(fd) - 3 < files.count, let f = files[Int(fd) - 3] else { return false }
        return f.bulk != nil
    }

    /// The whole contents of the file at `path`. A file longer than one read goes on over a ring on its node when its server serves one (D103: the
    /// reads of a long file in flight together, which is what a file across the cpu link needs), else on messages as before.
    public static func readFile(_ path: String) throws(FSError) -> [UInt8] {
        let fd = try open(path)
        defer { close(fd) }
        var out: [UInt8] = []
        while true {
            let chunk = try read(fd, max: NodeIPC.maxIO)
            if chunk.isEmpty { return out }
            out += chunk
            // A whole read came, so there may be much more: on a ring, if the file's node serves one.
            guard chunk.count == NodeIPC.maxIO, let f = files[Int(fd) - 3], !f.directory else { continue }
            let names = NodeIPC.resolved(NodeIPC.names(path))
            guard let (mount, rest) = resolve(names), let cap = try? mount.client.capability(joinedNames(rest)),
                  let client = try? NodeIPC.NodeClient(capability: cap)
            else { continue }                                                       // no node to attach to: on by messages
            var file = NodeFile(client, movedBulk: true)
            while true {
                let more: [UInt8]
                do throws(IPCError<NodeIPC.NodeError>) { more = try file.read(offset: UInt64(out.count), max: NodeFile.preferredIO) } catch { throw failure(error) }
                if more.isEmpty { return out }
                out += more
            }
        }
    }

    static func joinedNames(_ names: [String]) -> String {
        var out = ""
        var first = true
        for n in names { if !first { out += "/" }; out += n; first = false }
        return out
    }

    public static func close(_ fd: Int32) {
        guard fd >= 3, Int(fd) - 3 < files.count, let f = files[Int(fd) - 3] else { return }
        files[Int(fd) - 3] = nil
        if f.fid != 0, f.path == nil { try? f.mount.client.clunk([f.fid]) }
    }

    /// The names in the directory `path`.
    public static func list(_ path: String) throws(FSError) -> [String] {
        let names = NodeIPC.resolved(NodeIPC.names(path))
        guard let (mount, rest) = resolve(names) else {
            if let s = synthetic(names) { return s }
            throw .notFound
        }
        var out: [String] = []
        var cursor: UInt64 = 0
        while true {
            let ops: [NodeIPC.Op] = rest.isEmpty ? [.readdir(cursor: cursor, max: 16, fields: 0)] : [.walk(names: rest), .readdir(cursor: cursor, max: 16, fields: 0)]
            let r: NodeIPC.Reply
            do throws(IPCError<Never>) { r = try mount.client.batch(ops, open: false) } catch { throw .io }
            if let f = r.failure { throw failure(f) }
            guard case .dir(let batch) = r.results[r.results.count - 1] else { throw .io }
            for e in batch.entries { out.append(e.name) }
            if batch.done { break }
            cursor = batch.next
        }
        if let s = synthetic(names) { for n in s { out.append(n) } }
        return out
    }

    /// Whether `path` is a directory.
    public static func isDirectory(_ path: String) -> Bool {
        let names = NodeIPC.resolved(NodeIPC.names(path))
        guard let (mount, rest) = resolve(names) else { return synthetic(names) != nil }
        if rest.isEmpty { return true }
        guard let r = try? mount.client.batch([.walk(names: rest), .stat(fields: 0)], open: false), r.failure == nil,
              case .stat(let st) = r.results[1] else { return false }
        return st.qid.kind == .directory
    }

    /// Whether `path` exists.
    public static func exists(_ path: String) -> Bool {
        let names = NodeIPC.resolved(NodeIPC.names(path))
        guard let (mount, rest) = resolve(names) else { return synthetic(names) != nil }
        if rest.isEmpty { return true }
        guard let r = try? mount.client.batch([.walk(names: rest)], open: false) else { return false }
        return r.failure == nil
    }

    /// The mount and the names below it for `path`'s parent, and its last name.
    static func parent(_ path: String) throws(FSError) -> (mount: Mount, rest: [String], name: String) {
        let names = NodeIPC.resolved(NodeIPC.names(path))
        guard let (mount, rest) = resolve(names), let name = rest.last else { throw .noMount }
        return (mount, Array(rest.dropLast()), name)
    }

    /// Writes all of `bytes` to the file at `path`: made if it is not there, emptied first unless `append`.
    public static func writeFile(_ path: String, _ bytes: [UInt8], append: Bool = false) throws(FSError) {
        let (mount, dir, name) = try parent(path)
        let full = dir + [name]
        var at: UInt64 = 0
        if append {
            if let r = try? mount.client.batch([.walk(names: full), .stat(fields: NodeIPC.Fields.all)], open: false), r.failure == nil, case .stat(let st) = r.results[1] { at = st.size }
        } else if let r = try? mount.client.batch([.walk(names: full), .remove], open: false), r.failure != nil {}
        let exists = at > 0 || ((try? mount.client.batch([.walk(names: full)], open: false))?.failure == nil)
        if !exists {
            let r: NodeIPC.Reply
            do throws(IPCError<Never>) { r = try mount.client.batch((dir.isEmpty ? [] : [.walk(names: dir)]) + [.create(name: name, kind: .file)], open: false) } catch { throw .io }
            if let f = r.failure { throw failure(f) }
        }
        // A file longer than two writes goes through a channel of its own (NodeFile, D103): its first writes are messages, then a ring on it if
        // its server serves one, the writes behind waited for at the end. Else, or with no channel to be had, messages on the mount.
        if bytes.count > 2 * NodeIPC.maxIO, let cap = try? mount.client.capability(joinedNames(full)),
           let client = try? NodeIPC.NodeClient(capability: cap) {
            var file = NodeFile(client)
            var sent = 0
            do throws(IPCError<NodeIPC.NodeError>) {
                while sent < bytes.count {
                    let n = Swift.min(NodeFile.preferredIO, bytes.count - sent)
                    try file.write(offset: at + UInt64(sent), Array(bytes[sent..<sent + n]))
                    sent += n
                }
                try file.finish()
            } catch { throw failure(error) }
            return
        }
        var sent = 0
        repeat {
            let n = Swift.min(NodeIPC.maxIO, bytes.count - sent)
            let r: NodeIPC.Reply
            do throws(IPCError<Never>) { r = try mount.client.batch([.walk(names: full), .write(offset: at + UInt64(sent), data: Array(bytes[sent..<sent + n]))], open: false) } catch { throw .io }
            if let f = r.failure { throw failure(f) }
            sent += n
        } while sent < bytes.count
    }

    /// Writes `bytes` at offset 0 of the node at `path`, as it is (a control file takes a command that way); nothing is made or emptied.
    public static func writeNode(_ path: String, _ bytes: [UInt8]) throws(FSError) {
        let (mount, dir, name) = try parent(path)
        let r: NodeIPC.Reply
        do throws(IPCError<Never>) { r = try mount.client.batch([.walk(names: dir + [name]), .write(offset: 0, data: bytes)], open: false) } catch { throw .io }
        if let f = r.failure { throw failure(f) }
    }

    /// Writes all of `bytes` to the existing node at `path`, in order from offset 0, as many writes as the transfer limit asks; nothing is made or emptied.
    public static func writeNodeAll(_ path: String, _ bytes: [UInt8]) throws(FSError) {
        let (mount, dir, name) = try parent(path)
        var sent = 0
        repeat {
            let n = Swift.min(NodeIPC.maxIO, bytes.count - sent)
            let r: NodeIPC.Reply
            do throws(IPCError<Never>) { r = try mount.client.batch([.walk(names: dir + [name]), .write(offset: UInt64(sent), data: Array(bytes[sent..<sent + n]))], open: false) } catch { throw .io }
            if let f = r.failure { throw failure(f) }
            sent += n
        } while sent < bytes.count
    }

    /// Removes the file or empty directory at `path`.
    public static func remove(_ path: String) throws(FSError) {
        let (mount, dir, name) = try parent(path)
        let r: NodeIPC.Reply
        do throws(IPCError<Never>) { r = try mount.client.batch([.walk(names: dir + [name]), .remove], open: false) } catch { throw .io }
        if let f = r.failure { throw failure(f) }
    }

    /// Makes the directory `path`.
    public static func makeDirectory(_ path: String) throws(FSError) {
        let (mount, dir, name) = try parent(path)
        let r: NodeIPC.Reply
        do throws(IPCError<Never>) { r = try mount.client.batch((dir.isEmpty ? [] : [.walk(names: dir)]) + [.create(name: name, kind: .directory)], open: false) } catch { throw .io }
        if let f = r.failure { throw failure(f) }
    }

    /// Writes to the console (descriptors 1 and 2).
    /// The next bytes of the terminal's dev/cons (a line, or empty at the end of input); nil if no terminal's tree is mounted.
    public static func readConsole() -> [UInt8]? {
        var terminal = false
        for m in mounts where m.path.count == 2 && m.path[0] == "mnt" && m.path[1] == "term" { terminal = true }
        if !terminal { return nil }
        guard let (mount, dir, name) = try? parent("/mnt/term/dev/cons") else { return nil }
        guard let r = try? mount.client.batch([.walk(names: dir + [name]), .read(offset: 0, max: 4096)], open: false), r.failure == nil,
              r.results.count == 2, case .data(let bytes) = r.results[1] else { return nil }
        return bytes
    }

    /// With a terminal's tree mounted at /mnt/term (a cpu session), they go to its dev/cons; otherwise to the system log.
    public static func writeConsole(_ bytes: [UInt8]) {
        var terminal = false
        for m in mounts where m.path.count == 2 && m.path[0] == "mnt" && m.path[1] == "term" { terminal = true }
        if !terminal { Log.write(String(decoding: bytes, as: UTF8.self)); return }
        var at = 0
        while at < bytes.count {
            let n = min(bytes.count - at, NodeIPC.maxIO)
            do throws(FSError) { try writeNode("/mnt/term/dev/cons", Array(bytes[at..<(at + n)])) } catch { Log.write(String(decoding: bytes, as: UTF8.self)); return }
            at += n
        }
    }
}
