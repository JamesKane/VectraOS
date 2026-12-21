// [BM] plumber: Plan 9's plumber(4) over a Node tree: `send` takes a message and the rules choose its port; `rules` shows the rules and a write adds
// more; a file for each port the rules name, where a read waits for the next message and each session has its own copy. The routing is the
// Plumber library's (services/plumber/lib, the same sources Croi's build compiles). The rules' isfile and isdir stat the path through the
// plumber's namespace, the mounts its manifest gives it. There is nothing here to start a client program with yet: a rule whose port has no
// reader and whose action starts a program is refused (the write to `send` fails).
import IPC
import Node
import Plumber

final class Ports { var list: [(name: String, node: TreeNode)] = [] }

func say(_ text: String) { Log.write("athanor: plumber: " + text + "\n") }

/// What a path names in the namespace: a file, a directory, or nil if nothing (or a service, or outside every mount).
func kind(_ ns: Namespace, _ path: String) -> Rules.FileKind? {
    guard let s = try? ns.stat(path, fields: 0) else { return nil }
    switch s.qid.kind {
    case .file: return .file
    case .directory: return .directory
    case .service: return nil
    }
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do throws(Status) {
        let started = try Startup.run(at: startup)
        guard let endpoint = started.take(HandleType.user0) else { throw Status.invalid }
        let ns = Namespace()
        var i = 0
        while i < started.names.count {
            if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try? ns.mount(h, at: started.names[i]) }
            i += 1
        }
        let tree = Tree()
        let view = tree.makeView()
        let plumber: Plumber
        do throws(RuleError) {
            plumber = try Plumber(rules: Rules.defaults,
                                  host: PlumberHost(files: { kind(ns, $0) }, start: { _, _ in "no programs to start from here" }))
        } catch { say("its own rules: \(error.description)"); Process.exit(code: 0xe001) }
        let ports = Ports()
        func addPorts(_ view: TreeView) {
            for name in plumber.portNames where !ports.list.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
                let node = view.stream(name, NodeStream(perChannel: {
                    guard let reader = plumber.open(port: name) else { return NodeStreamChannel(take: { _ in [] }) }
                    return NodeStreamChannel(take: { reader.take($0) }, closed: { plumber.close(reader, port: name) })
                }))
                ports.list.append((name, node))
            }
        }
        addPorts(view)
        view.stream("send", NodeStream(take: { _ in [] }, write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
            do throws(PlumbError) {
                let port = try plumber.send(data)
                say("\(port): \(data.count) bytes")
                if let node = ports.list.first(where: { $0.name.utf8.elementsEqual(port.utf8) })?.node { tree.ready(node) }
                return UInt32(data.count)
            } catch {
                say("refused: \(error.text)")
                switch error {
                case .badMessage: throw .invalid
                case .noRule: throw .notFound
                case .noReader, .startFailed: throw .io
                }
            }
        }))
        view.text("rules", read: { plumber.rulesText }, write: { (text: String) throws(NodeError) in
            do throws(RuleError) { try plumber.append(rules: text); addPorts(view.inHandler) }
            catch { say("rules refused: \(error.description)"); throw .invalid }
        })
        ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
        ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
        let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
        var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
        server.connection.deferral = tree.deferral
        ipcAfterServe = { tree.commitWaits() }
        say("serving")
        try service.serve(&server)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
