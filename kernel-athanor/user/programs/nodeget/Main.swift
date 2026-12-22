// [BM] nodeget: a Node client of nodesrv: walks, stats, reads, lists a directory, opens a file and reads 32 KiB through the session
// Memory, opens a node capability and attaches a session to it, and is refused a bad name.
import IPC
import Node

nonisolated(unsafe) var pauseWord: UInt64 = 0
func pause() { _ = sys(Call.addrWait, address(of: &pauseWord), 0, 1, 0) }
func number(_ s: String?) -> Int? { guard let s else { return nil }; var n = 0; var any = false; for b in s.utf8 { if b >= 0x30 && b <= 0x39 { n = n * 10 + Int(b - 0x30); any = true } }; return any ? n : nil }

func bytesEqual(_ a: [UInt8], _ s: String) -> Bool { a.elementsEqual(s.utf8) }

func run(_ startup: UInt64) throws(Status) -> UInt64 {
    let service = try Startup.service(at: startup)
    var node = NodeIPC.NodeClient(channel: try service.duplicate(Rights.call | Rights.grant))
    do throws(IPCError<Never>) {
        let r = try node.batch([.walk(names: ["svc", "status"]), .stat(fields: NodeIPC.Fields.all), .read(offset: 0, max: 100)], open: false)
        guard r.failure == nil, r.results.count == 3, case .stat(let st) = r.results[1], st.size == 11, case .data(let d) = r.results[2],
              bytesEqual(d, "status: ok\n") else { return 10 }
        let l = try node.batch([.readdir(cursor: 0, max: 10, fields: 0)], open: false)
        guard l.failure == nil, case .dir(let dir) = l.results[0], dir.entries.count == 3, dir.done else { return 11 }
        let bad = try node.batch([.walk(names: [".."])], open: false)
        guard let f = bad.failure, f.code == NodeIPC.NodeError.badName.rawValue else { return 12 }
        let missing = try node.batch([.walk(names: ["nothing"])], open: false)
        guard let m = missing.failure, m.code == NodeIPC.NodeError.notFound.rawValue else { return 13 }
    } catch { return 14 }
    do throws(NodeIPC.NodeClient.Failure) {
        var big = try node.open("svc/big")
        let d = try big.read(offset: 0, max: 32_768)
        guard d.count == 32_768, d[32_767] == 0x42 else { return 21 }
    } catch { return 24 }
    // a capability for /svc, and a session of its own on it: bound to /svc, so "status" is there and "svc" is not
    var cap: Handle? = nil
    do throws(NodeIPC.NodeClient.Failure) {
        cap = try node.run([.walk(names: ["svc"])], open: true).takeNode()
    } catch { return 31 }
    guard let capability = cap else { return 32 }
    var svc = NodeIPC.NodeClient(channel: capability)
    do throws(IPCError<Never>) {
        let r = try svc.batch([.walk(names: ["status"]), .read(offset: 0, max: 100)], open: false)
        guard r.failure == nil, case .data(let d) = r.results[1], bytesEqual(d, "status: ok\n") else { return 33 }
        let n = try svc.batch([.walk(names: ["svc"])], open: false)
        guard n.failure != nil else { return 34 }
    } catch { return 35 }
    // a namespace over the service: whole-path calls, a writer, create and remove, a watch's event, Memory, a service node
    var step = "create, list and remove"
    let ns = Namespace()
    do { try ns.mount(try service.duplicate(Rights.call | Rights.grant), at: "/") } catch { return 50 }
    guard ns.readText("/svc/status") == "status: ok\n" else { return 51 }
    guard ns.writeText("/svc/ctl", "busy"), ns.readText("/svc/ctl") == "busy\n" else { return 52 }
    guard !ns.writeText("/svc/status", "no") else { return 53 }
    do {
        _ = try ns.create("/tmp/a", kind: .file)
        guard ns.writeText("/tmp/a", "hello"), ns.readText("/tmp/a") == "hello" else { return 54 }
        guard try ns.list("/tmp").count == 1 else { return 55 }
        var made = try ns.open("/tmp/a"); try made.remove()
        guard try ns.list("/tmp").isEmpty else { return 56 }
        do { _ = try ns.create("/svc/new", kind: .file); return 57 } catch .node(.unsupported) {} catch { return 58 }
        step = "a watch"
        var watcher = try ns.open("/svc/ctl")
        _ = try watcher.watch()
        guard ns.writeText("/svc/ctl", "seen") else { return 59 }
        let event = try watcher.nextEvent(deadline: Clock.monotonic() + 30_000_000_000)
        guard case .changed(let change) = event, change.kind == .modified else { return 60 }
        step = "a Memory"
        let blob = try ns.memory("/etc/blob", executable: false)
        guard blob.size == 11 else { return 61 }
        let at = try Memory.map(shared: blob.vmo, length: 4096, Prot.read)
        let first = load8(at), last = load8(at + 10)
        try Memory.unmap(at, length: 4096)
        guard first == 0x6d, last == 0x65 else { return 62 }
        step = "a service node"
        let chan = try ns.connect("/svc/self")
        var own = NodeIPC.NodeClient(channel: chan)
        guard try own.readText("name") == "self\n" else { return 63 }
        step = "a held read"
        // a read at a stream waits until another session writes: the writer waits for the server to say one call is held
        let writers = try service.duplicate(Rights.call | Rights.grant).release(), changers = try service.duplicate(Rights.call | Rights.grant).release()
        var reader = try ns.open("/svc/pipe")
        let writer = try Thread.spawn {
            var c = NodeIPC.NodeClient(channel: Handle(raw: writers))
            while (number(try? c.readText("svc/waiting")) ?? 0) < 1 { pause() }
            _ = try? c.writeText("hello pipe", "svc/pipe")
        }
        let got = try reader.read(offset: 0, max: 100)
        guard bytesEqual(got, "hello pipe") else { return 70 }
        _ = consume writer
        step = "a changing status"
        // a status answered on change: the first read is at once, the second waits for the next change
        var changing = try ns.open("/svc/state")
        guard try changing.readText() == "seen\n" else { return 71 }
        let changer = try Thread.spawn {
            var c = NodeIPC.NodeClient(channel: Handle(raw: changers))
            while (number(try? c.readText("svc/looked")) ?? 0) < 2 { pause() }
            _ = try? c.writeText("later", "svc/ctl")
        }
        guard try changing.readText() == "later\n" else { return 72 }
        _ = consume changer
        step = "300 opened and dropped"
        // 300 opened and dropped: the server is back to the sessions it had
        guard let before = number(ns.readText("/svc/sessions")) else { return 80 }
        for _ in 0..<300 { var c = try ns.open("/svc/status"); _ = try c.read(offset: 0, max: 1) }
        var settled = false
        for _ in 0..<2000 { if let now = number(ns.readText("/svc/sessions")), now <= before { settled = true; break }; pause() }
        guard settled else { return 81 }
    } catch {
        var why = "another error"
        if let n = error as? NamespaceError {
            why = "the namespace's"
            if case .node(let code) = n { why = "node error " + String(code.rawValue) }
        } else if let f = error as? NodeIPC.NodeClient.Failure {
            switch f {
            case .transport(let s): why = "transport status " + String(s.rawValue)
            case .remote(let code): why = "node error " + String(code.rawValue)
            case .wire: why = "a wire error"
            }
        } else if let f = error as? IPCError<Never> {
            if case .transport(let s) = f { why = "event status " + String(s.rawValue) } else { why = "an event's wire error" }
        } else if let s = error as? Status { why = "status " + String(s.rawValue) }
        Log.write("athanor: nodeget: failed at " + step + ": " + why + "\n")
        return 64
    }
    Log.write("athanor: nodeget: walks, reads, a listing, an opened file with 32 KiB through the session memory, a node capability's own session, and a namespace with writes, create, remove, a watch's event, Memory, a service node, held reads at a stream and 300 sessions dropped\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(startup) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
