// [BM] nodeget: a Node client of nodesrv: walks, stats, reads, lists a directory, keeps a fid open and reads 32 KiB through the session
// Memory, opens a node capability and attaches a session to it, and is refused a bad name.
import IPC
import Node

func bytesEqual(_ a: [UInt8], _ s: String) -> Bool { a.elementsEqual(s.utf8) }

func run(_ startup: UInt64) throws(Status) -> UInt64 {
    let service = try Startup.service(at: startup)
    let session = try IPCSession.attach(to: service)
    var node = NodeIPC.NodeClient(session: session)
    do throws(IPCError<Never>) {
        let r = try node.batch([.walk(names: ["svc", "status"]), .stat(fields: NodeIPC.Fields.all), .read(offset: 0, max: 100)], open: false)
        guard r.failure == nil, r.results.count == 3, case .stat(let st) = r.results[1], st.size == 11, case .data(let d) = r.results[2],
              bytesEqual(d, "status: ok\n") else { return 10 }
        let l = try node.batch([.readdir(cursor: 0, max: 10, fields: 0)], open: false)
        guard l.failure == nil, case .dir(let dir) = l.results[0], dir.entries.count == 2, dir.done else { return 11 }
        let bad = try node.batch([.walk(names: [".."])], open: false)
        guard let f = bad.failure, f.code == NodeIPC.NodeError.badName.rawValue else { return 12 }
        let missing = try node.batch([.walk(names: ["nothing"])], open: false)
        guard let m = missing.failure, m.code == NodeIPC.NodeError.notFound.rawValue else { return 13 }
    } catch { return 14 }
    do throws(IPCError<NodeIPC.NodeError>) {
        let a = try node.openFid([.walk(names: ["svc", "big"])], fid: 1, ahead: 16, clunk: [])
        guard a.failure == nil, let ahead = a.data, ahead.count == 16 else { return 20 }
        let r = try node.fidBatch(1, [.read(offset: 0, max: 32_768)], open: false, clunk: [])
        guard r.failure == nil, case .data(let d) = r.results[0], d.count == 32_768, d[32_767] == 0x42 else { return 21 }
        try node.clunk([1])
        do { _ = try node.fidBatch(1, [], open: false, clunk: []); return 22 } catch .remote(.notFound) {} catch { return 23 }
    } catch { return 24 }
    // a capability for /svc, and a session of its own on it: bound to /svc, so "status" is there and "svc" is not
    var cap: Handle? = nil
    do throws(IPCError<Never>) {
        let r = try node.batch([.walk(names: ["svc"])], open: true)
        guard r.failure == nil else { return 30 }
        cap = r.takeNode()
    } catch { return 31 }
    guard let capability = cap else { return 32 }
    let bound = try IPCSession.attach(to: capability)
    var svc = NodeIPC.NodeClient(session: bound)
    do throws(IPCError<Never>) {
        let r = try svc.batch([.walk(names: ["status"]), .read(offset: 0, max: 100)], open: false)
        guard r.failure == nil, case .data(let d) = r.results[1], bytesEqual(d, "status: ok\n") else { return 33 }
        let n = try svc.batch([.walk(names: ["svc"])], open: false)
        guard n.failure != nil else { return 34 }
    } catch { return 35 }
    Log.write("athanor: nodeget: walks, reads, a listing, a fid with 32 KiB through the session memory, and a node capability's own session\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(startup) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
