// The byte link to the host: a serial device of devmgr's (/dev/serial0, virtio-console(3)). A read of its `data` waits, so a thread of its own
// reads it, and `receive` answers at once with what has come.
import IPC
import Node
import Sys

final class SerialLink: @unchecked Sendable {
    let came = Locked<[UInt8]>([])
    let sending = Lock()
    var out: NodeIPC.NodeClient

    /// The device at `path`; nil if there is none.
    init?(_ ns: Namespace, _ path: String) {
        guard var file = try? ns.open(path), let writer = try? ns.open(path) else { return nil }
        out = writer
        let raw = file.takeChannel().release()
        guard let reader = try? Thread.spawn({ [self] in
            var file = NodeIPC.NodeClient(channel: Handle(raw: raw))
            while true {
                guard let bytes = try? file.read(offset: 0, max: 16384), !bytes.isEmpty else {     // the driver ended: the device again, once it is back
                    sleep(until: Clock.monotonic() + 100_000_000)
                    if var again = try? ns.open(path) { file = NodeIPC.NodeClient(channel: again.takeChannel()) }
                    continue
                }
                came.withLock { $0 += bytes }
            }
        }) else { return nil }
        _ = reader.release()
    }

    func receive() -> [UInt8] { came.withLock { let b = $0; $0 = []; return b } }

    func send(_ bytes: [UInt8]) throws(Status) {
        sending.lock()
        defer { sending.unlock() }
        guard let n = try? out.write(offset: 0, bytes), Int(n) == bytes.count else { throw .revoked }
    }
}
