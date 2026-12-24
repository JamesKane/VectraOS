// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import FDIO
import IPC
import Node
import Sys
import TDNative

/// The programs rc's test (user/test/rc/stdio.rc) starts, one file under each
/// of their names in the boot image's bin/: each reads its stdin and writes
/// its stdout, and nothing else unless it says so.
@main struct RcTools {
    static func main() {
        let args = Startup.current.args
        let path = Array((args.first ?? "").utf8)
        let base = path[(path.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0)...]
        switch String(decoding: base, as: UTF8.self) {
        case "t-cat":
            // What it reads, or with /dev/fd/N that descriptor.
            var fd: Int32 = 0
            if args.count > 1 {
                fd = 0
                for b in args[1].utf8.dropFirst(8) { fd = fd * 10 + Int32(b) - 48 }
            }
            while let bytes = read(fd) { write(1, bytes) }
        case "t-upper":
            while let bytes = read(0) { write(1, bytes.map { $0 >= 97 && $0 <= 122 ? $0 - 32 : $0 }) }
        case "t-count":
            // Its bytes and its lines.
            var bytes = 0, lines = 0
            while let some = read(0) {
                bytes += some.count
                for b in some where b == 10 { lines += 1 }
            }
            print("\(bytes) \(lines)")
        case "t-one":
            // The first line, and no more.
            var line: [UInt8] = []
            while let bytes = read(0) {
                line += bytes
                if let end = line.firstIndex(of: 10) {
                    write(1, Array(line[...end]))
                    break
                }
            }
        case "t-yes": while true { print("y") }
        case "t-three": write(3, Array("three\n".utf8))
        case "t-err":
            print("out")
            write(2, Array("err\n".utf8))
        case "t-turns":
            // "a" to 1 and "b" to 2, in turn, 1000 times.
            for _ in 0..<1000 {
                write(1, [97])
                write(2, [98])
            }
        case "t-code": td_exit(3)
        case "t-wait": while true { sleep(until: Clock.monotonic() + 3_600_000_000_000) }
        case "t-says": "it says why".withCString { unsafe td_exits($0) }
        case "t-fails": Process.fail("it can't go on")
        // posix_spawn's (user/tier1/spawn-test.c): one that faults, one killed
        // (the code the kernel gives a domain it ends), one that goes on, and
        // whether its directory is DIR and whether it can open PATH.
        case "t-fault": store8(8, 0)
        case "t-killed": _ = sys(Call.domainKill, Process.own, 0xdead << 48)
        case "t-sleep": while true { sleep(until: Clock.monotonic() + 1_000_000_000) }
        case "t-in": td_exit(args.count > 1 && args[1] == FDIO.currentDirectory ? 0 : 1)
        case "t-has": if args.count > 1, case .success = FDIO.open(args[1], flags: OpenFlags.readOnly) { td_exit(0) } else { td_exit(1) }
        // Directories made and files removed, from its own directory.
        case "t-mkdir": for a in args.dropFirst() { guard case .success = FDIO.makeDirectory(a) else { td_exit(1) } }
        case "t-rm": for a in args.dropFirst() { guard case .success = FDIO.unlink(a) else { td_exit(1) } }
        case "t-tree": serve()
        default: td_exit(127)
        }
        td_exit(0)
    }

    static func read(_ fd: Int32) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: 1000)
        let n = unsafe buffer.withUnsafeMutableBytes { b in unsafe td_stdio_read_fd(fd, b.baseAddress!, UInt64(b.count)) }
        return n > 0 ? Array(buffer[..<Int(n)]) : nil
    }

    static func write(_ fd: Int32, _ bytes: [UInt8]) {
        _ = unsafe bytes.withUnsafeBytes { b in
            unsafe fd == 2 ? td_stderr_write(b.baseAddress!, b.count) : td_stdio_write_fd(fd, b.baseAddress!, UInt64(b.count))
        }
    }

    /// A directory to make files in, as a service.
    static func serve() -> Never {
        do throws(Status) {
            guard let export = Startup.current.export() else { throw .badHandle }
            let dispatcher = try IPCDispatcher()
            let tree = NodeTree(dispatcher: dispatcher)
            tree.directory("box", allowsCreate: true, maxClientFile: 1 << 20)
            try tree.serve(export)
            dispatcher.run()
        } catch { Process.fail("can't serve") }
        Process.fail("ended")
    }
}
