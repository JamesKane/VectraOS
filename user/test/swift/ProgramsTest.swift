// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Loader
import Sys

/// What the launcher knows of the programs a service starts, and those
/// they start (kernel-athanor/programs-started.cmake's programstest). `child`
/// is a program the suite starts.
@main
struct ProgramsTest {
    static func main() {
        let args = Startup.current.args
        if args.count > 2, args[1] == "child" { StartedChild.run(args[2]) }
        ProgramsSuite.run()
    }
}

/// A started program: it says who it is, and then does what it was asked.
enum StartedChild {
    /// The number the kernel gives this program's domain (cap_info): its pid.
    static func number(_ domain: UInt64) -> UInt64 { sys(Call.capInfo, domain).r3 }

    static func run(_ what: String) -> Never {
        print("\(number(Process.own))")
        if what == "starts" {
            // One of its own, whose number is said too, and which is left running.
            guard let programs = StartedProgram.Image(), let made = programs.start("waits") else { td_exit(1) }
            print("\(made.number)")
            _ = td_stdout_flush()
            wait()
        }
        _ = td_stdout_flush()
        if what == "faults" {
            unsafe nowhere = unsafe UnsafeMutablePointer<UInt32>(bitPattern: 0x10)
            store(7)
        }
        wait()
    }

    nonisolated(unsafe) static var nowhere: UnsafeMutablePointer<UInt32>? = nil
    @inline(never) static func store(_ v: UInt32) { if let p = unsafe nowhere { unsafe p.pointee = v } }

    /// Until its stdin ends, which its parent never says; then it is killed.
    static func wait() -> Never {
        var byte: UInt8 = 0
        while unsafe td_stdin_read(&byte, 1) > 0 {}
        td_exit(3)
    }
}

/// A program the suite, or a child of its, has started.
final class StartedProgram {
    final class Image {
        let image: Handle
        let bootfs: Bootfs
        let code: SharedCode
        init?() {
            guard let handle = Startup.current.take(HandleType.bootfs), let bootfs = try? Bootfs.map(handle.raw, me: Process.own),
                  let code = try? SharedCode(image: handle.raw) else { return nil }
            image = handle
            self.bootfs = bootfs
            self.code = code
        }
        func start(_ what: String) -> StartedProgram? { try? StartedProgram(self, what) }
    }

    let program: Spawned
    let stdio: ChildStdio
    var number: UInt64 { StartedChild.number(program.domain) }

    init(_ from: Image, _ what: String) throws(Status) {
        guard let made = try? Program.load(from.bootfs, "bin/programstest", shared: from.code, me: Process.own, sched: Process.sched,
                                           authority: 3, stackPages: 4) else { throw .invalid }
        program = made
        var block = StartupBuilder()
        block.args = ["programstest", "child", what]
        block.add(HandleType.bootfs, raw: try made.give(from.image.raw, rights: (Rights.mapRead | Rights.grant).bits))
        stdio = try ChildStdio(for: made, in: &block, descriptors: [(0, true), (1, false)])
        try made.start(block)
    }
    deinit { close(raw: program.domain) }

    /// The next `lines` lines it says.
    func says(_ lines: Int) -> [String] {
        var bytes: [UInt8] = []
        var ends = 0
        while ends < lines, let more = try? stdio.read(), !more.isEmpty {
            for b in more { if b == 0x0A { ends += 1 } }
            bytes += more
        }
        return bytes.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) }
    }

    func kill() -> UInt64 {
        _ = sys(Call.domainKill, program.domain, 9)
        return program.exitCode()
    }
}
