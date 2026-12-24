// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Loader
import Sys
import TDNative

/// A child's descriptors from its parent's side (Sys's ChildStdio, the
/// floor's stdio.c), its exit string, and what a write to a descriptor whose
/// reader has gone does to it (note(2)). The children are this program again
/// (`ChildProgram`), which the manifest's `programs` lets it start.
enum ChildSuite {
    static func run() {
        guard let handle = Startup.current.take(HandleType.bootfs) else { return check(false, "the boot image") }
        do throws(Status) {
            let programs = try Programs(handle)
            try echo(programs)
            try hangup(programs)
            try descriptors(programs)
            try none(programs)
            try directory(programs)
            try killed(programs)
            try drained(programs)
            try closedPipe(programs)
            try handled(programs)
            try refused(programs)
        } catch { check(Int64(error.rawValue), is: 0, "a child's descriptors") }
        print("swift: child passed")
    }

    final class Programs {
        let image: Handle
        let bootfs: Bootfs
        let code: SharedCode
        init(_ image: consuming Handle) throws(Status) {
            bootfs = try Bootfs.map(image.raw, me: Process.own)
            code = try SharedCode(image: image.raw)
            self.image = image
        }
        func load() -> Spawned? {
            try? Program.load(bootfs, "bin/systest", shared: code, me: Process.own, sched: Process.sched, authority: 1, stackPages: 4)
        }
    }

    /// A started child.
    final class Child {
        let program: Spawned
        let stdio: ChildStdio
        let said: ExitString

        init(_ programs: Programs, _ what: String, _ descriptors: [(fd: Int32, childReads: Bool)] = [(0, true), (1, false)],
             directory: String? = nil) throws(Status) {
            guard let program = programs.load() else { throw .invalid }
            self.program = program
            var block = StartupBuilder()
            block.args = ["systest", "child", what]
            if let directory { block.directory = directory }
            stdio = try ChildStdio(for: program, in: &block, descriptors: descriptors)
            said = try ExitString(for: program, in: &block)
            try program.start(block)
        }
        deinit { _ = sys(Call.capClose, program.domain) }

        /// Its exit code, once it has ended.
        func end() -> Int64 { Int64(bitPattern: program.exitCode()) }
        /// Lets another thread run until the child sleeps on `fd`'s ring.
        func asleep(_ fd: Int32) { while let s = stdio.stream(fd), !s.childSleeps { _ = sched_yield() } }
    }

    static let note = "sys: write on closed pipe"

    /// What it reads comes back, through both rings many times over.
    static func echo(_ programs: Programs) throws(Status) {
        var pattern = [UInt8](repeating: 0, count: 20_000)
        for i in pattern.indices { pattern[i] = UInt8(truncatingIfNeeded: i &* 7 &+ i >> 8) }
        let child = try Child(programs, "echo")
        try child.stdio.write(pattern)
        try child.stdio.closeInput()
        let out = try child.stdio.readAll()
        check(out == Array("got 20000 bytes\n".utf8) + pattern, "a child's stdin and stdout, each to its end")
        check(child.end(), is: 5, "and its exit code")
        check(child.said.read().isEmpty, "a code alone says nothing")
    }

    /// Its parent's side gone is its input's end.
    static func hangup(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "hangup")
        child.asleep(0)
        child.stdio.stream(0)!.hangUp()
        check(child.end(), is: 6, "a child asleep in a read sees its parent go")
    }

    /// Each descriptor a ring of its own, given in any order.
    static func descriptors(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "descriptors", [(4, true), (0, true), (3, false), (2, false), (1, false)])
        try child.stdio.stream(4)!.write(Array("four".utf8))
        try child.stdio.stream(4)!.closeInput()
        check(try child.stdio.stream(3)!.readAll() == Array("three four".utf8), "fds 3 and 4, each ended")
        check(try child.stdio.stream(2)!.readAll() == Array("err\n".utf8), "stderr on a ring of its own")
        check(try child.stdio.readAll() == Array("out\n".utf8), "and stdout without it")
        check(child.end(), is: 8, "that child's end")
        guard let another = programs.load() else { return check(false, "a program") }
        var block = StartupBuilder()
        for wrong: [(fd: Int32, childReads: Bool)] in [[(64, true)], [(-1, true)], [(5, true), (5, false)]] {
            check((try? ChildStdio(for: another, in: &block, descriptors: wrong)) == nil, "a number out of range, or twice")
        }
        _ = sys(Call.domainKill, another.domain, 0)
        _ = sys(Call.capClose, another.domain)
    }

    /// Given none, it is as a service is.
    static func none(_ programs: Programs) throws(Status) {
        check(try Child(programs, "none", []).end(), is: 9, "a child given no descriptors has none")
    }

    /// It starts in its parent's directory, or the one its parent says.
    static func directory(_ programs: Programs) throws(Status) {
        // The block's word 44: 0 for `/`, or the place of one more name.
        var block = StartupBuilder()
        block.names = ["/one"]
        func word(_ bytes: [UInt8]) -> Int { Int(bytes[44]) | Int(bytes[45]) << 8 | Int(bytes[46]) << 16 | Int(bytes[47]) << 24 }
        check(block.directory == "/" && word(block.bytes()) == 0 && block.bytes()[36] == 1, "a block for / has no name for it")
        block.directory = "/two"
        check(word(block.bytes()) == 2 && block.bytes()[36] == 2 && block.names == ["/one"], "and one for another has, last")
        block.directory = "relative"
        check(word(block.bytes()) == 0, "a name that is no absolute path is /")

        func says(_ child: Child) throws(Status) -> String {
            let out = String(decoding: try child.stdio.readAll(), as: UTF8.self)
            check(child.end(), is: 12, "a child that says its directory")
            return out
        }
        check(try says(Child(programs, "directory")) == "/ /\n", "in / as its parent")
        check(try says(Child(programs, "directory", directory: "/a b/\u{E9}")) == "/a b/\u{E9} /a b/\u{E9}\n", "where its parent says")
        Process.directory = "/moved"
        defer { Process.directory = "/" }
        check(Startup.current.directory == "/" && Process.directory == "/moved", "where it started, and where it is")
        check(try says(Child(programs, "directory")) == "/moved /moved\n", "and where its parent has gone")
    }

    /// A child killed ends its descriptors, after what it wrote.
    static func killed(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "waits")
        check(try child.stdio.read() == Array("here\n".utf8), "what it wrote")
        child.asleep(0)
        check(!child.stdio.gone, "it is there")
        _ = sys(Call.domainKill, child.program.domain, 3)
        check(try child.stdio.read().isEmpty && child.stdio.gone, "its end is its stdout's")
        check((try? child.stdio.write([1])) == nil, "and nothing more is written to it")
        check(child.end(), is: 3, "the killer's code")
    }

    /// A child on a full ring sleeps, and goes on once it is read.
    static func drained(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "bytes")
        child.asleep(1)
        check(Int64(try child.stdio.readAll().count), is: 100_000, "all it wrote, from a full ring on")
        check(child.end(), is: 7, "and it ended by itself")
    }

    /// A write whose reader has gone ends the writer with the note as its
    /// exit string: asleep on a full ring, between writes, on a descriptor above
    /// 2, by the libc, and by what exit writes out.
    static func closedPipe(_ programs: Programs) throws(Status) {
        let full = try Child(programs, "bytes")
        full.asleep(1)
        full.stdio.stream(1)!.hangUp()
        check(full.end(), is: 1, "a writer asleep on a full ring ends")
        check(full.said.read() == note, "with the note as its status")

        for (what, fd) in [("lines", Int32(1)), ("three", 3), ("stderr", 2), ("libc", 1)] {
            let child = try Child(programs, what, [(0, true), (1, false), (2, false), (3, false)])
            check(!(try child.stdio.stream(fd)!.read().isEmpty), "a writer without end writes")
            child.stdio.stream(fd)!.hangUp()
            check(child.end(), is: 1, "and ends once its reader has gone")
            check(child.said.read() == note, "with the note")
        }

        // Its reader goes first, and then it is told to go on.
        for (what, code, said) in [("last", Int64(1), note), ("silent", 10, "")] {
            let child = try Child(programs, what)
            child.stdio.stream(1)!.hangUp()
            try child.stdio.closeInput()
            check(child.end(), is: code, "a partial line written out at exit, or nothing written")
            check(child.said.read() == said, "raises the note, or doesn't")
        }

        // What was written before its reader went is no error.
        let early = try Child(programs, "early")
        check(try early.stdio.read() == Array("early\n".utf8), "a line")
        early.stdio.stream(1)!.hangUp()
        try early.stdio.closeInput()
        check(early.end(), is: 11, "a program that writes no more goes on")
    }

    /// A handler that takes the note leaves a write that failed.
    static func handled(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "handled")
        child.stdio.stream(1)!.hangUp()
        try child.stdio.closeInput()
        check(child.end(), is: 1, "a program that takes the note ends as it says")
        check(child.said.read() == "handled", "with a status of its own")
    }

    /// One that doesn't take it is as no handler.
    static func refused(_ programs: Programs) throws(Status) {
        let child = try Child(programs, "refused")
        child.stdio.stream(1)!.hangUp()
        try child.stdio.closeInput()
        check(child.end(), is: 1, "a program whose handler refuses the note ends")
        check(child.said.read() == note, "with the note")
    }
}

/// The children: `systest child WHAT`.
enum ChildProgram {
    static func readAll(_ fd: Int32 = 0) -> [UInt8] {
        var all: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 1000)
        while true {
            let n = buffer.withUnsafeMutableBytes { b in
                unsafe fd == 0 ? td_stdin_read(b.baseAddress!, b.count) : Int(td_stdio_read_fd(fd, b.baseAddress!, UInt64(b.count)))
            }
            if n <= 0 { return all }
            all += buffer[..<n]
        }
    }

    static func write(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { b in
            switch fd {
            case 1: unsafe td_stdout_write(b.baseAddress!, b.count)
            case 2: unsafe td_stderr_write(b.baseAddress!, b.count)
            default: unsafe td_stdio_write_fd(fd, b.baseAddress!, UInt64(b.count))
            }
        }
    }

    static func run(_ what: String) -> Never {
        switch what {
        case "echo":
            let all = readAll()
            print("got \(all.count) bytes")
            _ = write(1, all)
            td_exit(5)
        case "hangup":
            _ = readAll()
            td_exit(6)
        case "descriptors":
            print("out")
            _ = write(2, Array("err\n".utf8))
            var reads = false
            guard unsafe td_stdio_has(4, &reads), reads, unsafe td_stdio_has(3, &reads), !reads, !td_stdio_has(5, nil)
            else { td_exit(1) }
            _ = write(3, Array("three ".utf8) + readAll(4))
            td_exit(8)
        case "none":
            for fd in 0..<Int32(TD_STDIO_FD_LIMIT) where td_stdio_has(fd, nil) { td_exit(1) }
            td_exit(readAll().isEmpty ? 9 : 1)
        case "directory":
            // Sys's, and the floor's.
            print(unsafe Process.directory + " " + String(cString: td_startup_directory()))
            td_exit(12)
        case "waits":
            print("here")
            _ = readAll()
            td_exit(1)
        case "bytes":
            _ = write(1, [UInt8](repeating: 0x61, count: 100_000))
            td_exit(7)
        case "lines": while true { print("y") }
        case "three": while true { _ = write(3, [0x33]) }
        case "stderr": while true { _ = write(2, [0x32]) }
        case "libc": while true { _ = unsafe puts("y") }
        case "last":
            _ = readAll()
            _ = write(1, [0x6C])
            td_exit(0)
        case "silent":
            _ = readAll()
            td_exit(10)
        case "early":
            print("early")
            _ = readAll()
            td_exit(11)
        case "handled":
            let notes = Locked(0)
            do throws(Status) {
                try Note.notify { note in
                    notes.withLock { $0 += note == ChildSuite.note ? 1 : 100 }
                    return true
                }
            } catch { td_exit(2) }
            _ = readAll()
            guard !write(1, Array("one\n".utf8)), notes.withLock({ $0 }) == 1 else { td_exit(3) }
            guard unsafe puts("two") == EOF, unsafe __errno_location().pointee == EPIPE, unsafe ferror(stdout) != 0 else { td_exit(4) }
            _ = write(1, [0x61])  // part of a line, which waits
            guard unsafe fflush(stdout) == EOF else { td_exit(5) }
            let taken = notes.withLock { $0 }
            (taken >= 3 && taken < 100 ? "handled" : "miscounted").withCString { unsafe td_exits($0) }
        case "refused":
            try? Note.notify { _ in false }
            _ = readAll()
            print("one")
            td_exit(0)
        default: td_exit(1)
        }
    }
}
