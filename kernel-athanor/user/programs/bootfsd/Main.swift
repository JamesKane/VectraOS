// [BM] bootfsd: the boot image as a read-only Node tree: every file of the bootfs at its name (`athanor/cat`, `etc/manifests/base-test.manifest`, ...),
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
        let dispatcher = try IPCDispatcher()
        let tree = NodeTree(dispatcher: dispatcher)
        let last = Last()
        for f in bootfs.files(prefix: "") {
            let offset = f.offset, length = f.length
            tree.device(f.name, size: { length }, read: { at, max in
                if last.offset != offset { last.bytes = bootfs.bytes(offset: offset, length: length); last.offset = offset }
                return at >= length ? [] : Array(last.bytes[Int(at)..<min(last.bytes.count, Int(at) + max)])
            })
        }
        try tree.serve(endpoint)
        Log.write("athanor: bootfsd: serving \(bootfs.files(prefix: "").count) files\n")
        dispatcher.run()
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
