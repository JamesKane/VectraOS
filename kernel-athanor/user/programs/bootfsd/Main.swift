// [BM] bootfsd: the boot image as a read-only Node tree: every file of the bootfs at its name (`athanor/cat`, `athanor/manifests/base-test`, ...),
// directories for the slashes. Its endpoint arrives as `user0` and the image as its `bootfs` handle. A file's bytes are copied out of the image for
// a read, the last one kept so reading it through is one copy.
import IPC
import Node

final class Last: @unchecked Sendable { var offset: UInt64 = .max; var bytes: [UInt8] = [] }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do throws(Status) {
        let started = try Startup.run(at: startup)
        guard let endpoint = started.take(HandleType.user0), let image = started.take(HandleType.bootfs) else { throw Status.invalid }
        let bootfs = try Bootfs.map(image.release(), me: Process.own)
        let tree = Tree()
        let last = Last()
        var directories: [(path: String, node: TreeNode)] = []
        func directory(_ path: [String]) -> TreeNode {
            var parent = tree.root
            var at = ""
            for name in path {
                at += "/" + name
                if let d = directories.first(where: { $0.path == at }) { parent = d.node; continue }
                let d = tree.directory(name, in: parent)
                directories.append((at, d))
                parent = d
            }
            return parent
        }
        for f in bootfs.files(prefix: "") {
            var parts: [String] = []
            var current = ""
            for b in f.name.utf8 { if b == UInt8(ascii: "/") { parts.append(current); current = "" } else { current.unicodeScalars.append(Unicode.Scalar(b)) } }
            let leaf = current
            let parent = directory(parts)
            let offset = f.offset, length = f.length
            tree.file(leaf, in: parent) {
                if last.offset != offset { last.bytes = bootfs.bytes(offset: offset, length: length); last.offset = offset }
                return last.bytes
            }
        }
        ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session) } }
        let service = IPCService(endpoint: endpoint, rootNode: 0)
        var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
        server.connection.deferral = tree.deferral
        ipcAfterServe = { tree.commitWaits() }
        Log.write("athanor: bootfsd: serving \(bootfs.files(prefix: "").count) files\n")
        try service.serve(&server)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
