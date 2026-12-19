// [BM] rc on Athanor: the interpreter (Rc, shell/rc/lib) over this machine's namespace (FDIO) and programs (bootfs). Its startup gives it
// the mounts (names and nsDir handles), the bootfs image (a handle) and its arguments (`-c text`, or a script file). Programs are
// /bin/<name>, the bootfs files athanor/<name>; they are started in domains of their own with rc's mounts, and write to the console.
import FDIO
import IPC
import Node
import Rc

final class Console: RcStream {
    func write(_ bytes: [UInt8]) { FS.writeConsole(bytes) }
    func read() -> [UInt8]? { FS.readConsole() }
    func close() {}
}

/// A file opened to read.
final class FileStream: RcStream {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    var source: Bool? { true }
    func write(_ bytes: [UInt8]) {}
    func read() -> [UInt8]? {
        guard let b = try? FS.read(fd, max: 4096), !b.isEmpty else { return nil }
        return b
    }
    func close() { FS.close(fd) }
}

/// An in-memory pipe: what is written is read, in order, then the end.
final class MemoryPipe: RcStream {
    var buffer: [UInt8] = []
    func write(_ bytes: [UInt8]) { buffer += bytes }
    func read() -> [UInt8]? {
        if buffer.isEmpty { return nil }
        let out = buffer
        buffer = []
        return out
    }
    func close() {}
}

/// A file opened to write or append: what is written is kept and goes to the file when the stream closes.
final class WriteStream: RcStream {
    let path: String
    var append: Bool
    var buffer: [UInt8] = []
    init(_ path: String, append: Bool) { self.path = path; self.append = append }
    func write(_ bytes: [UInt8]) { buffer += bytes }
    func read() -> [UInt8]? { nil }
    func close() { do { try FS.writeFile(path, buffer, append: append) } catch { Log.write("athanor: rc: write failed " + path + "\n") }; buffer = [] }
}

final class ProgramJob: RcJob {
    let program: Spawned
    var code: UInt64? = nil
    init(_ program: Spawned) { self.program = program }
    var id: UInt64 { program.domain }
    func wait() -> String {
        if code == nil { code = program.exitCode() }
        return code == 0 ? "" : "exit \(code!)"
    }
}

final class FailedJob: RcJob {
    var id: UInt64 { 0 }
    func wait() -> String { "can't start" }
}

final class AthanorSystem: RcSystem {
    let bootfs: Bootfs
    var cwd = "/"
    init(bootfs: Bootfs) { self.bootfs = bootfs }

    func absolute(_ path: String) -> String {
        if path.utf8.first == UInt8(ascii: "/") { return path }
        return cwd.utf8.last == UInt8(ascii: "/") ? cwd + path : cwd + "/" + path
    }

    /// The bootfs name of the program at /bin/<name>.
    func program(_ path: String) -> String? {
        let names = NodeIPC.names(path)
        guard names.count == 2, NodeIPC.same(names[0], "bin") else { return nil }
        let name = "athanor/" + names[1]
        return bootfs.find(name) != nil ? name : nil
    }

    func open(_ path: String, _ mode: RcOpen) -> RcStream? {
        switch mode {
        case .read:
            guard let fd = try? FS.open(absolute(path)) else { return nil }
            return FileStream(fd)
        case .write, .append:
            let p = absolute(path)
            if FS.isDirectory(p) { return nil }
            do { try FS.writeFile(p, [], append: { if case .append = mode { return true } else { return false } }()) } catch { Log.write("athanor: rc: can't write " + p + ": " + { switch error { case .notFound: return "not found"; case .notDirectory: return "not a directory"; case .isDirectory: return "is a directory"; case .badDescriptor: return "bad descriptor"; case .io: return "i/o"; case .noMount: return "no mount" } }() + "\n"); return nil }
            return WriteStream(p, append: true)                                              // what follows goes after what is there now
        case .readWrite: return nil
        }
    }
    func pipe() -> (RcStream, RcStream) { let p = MemoryPipe(); return (p, p) }
    /// The volume file of the program at /bin/<name> that is not in the boot image: /data/bin/<name>.
    func volumeProgram(_ path: String) -> String? {
        let names = NodeIPC.names(path)
        guard names.count == 2, NodeIPC.same(names[0], "bin") else { return nil }
        let file = "/data/bin/" + names[1]
        return FS.exists(file) && !FS.isDirectory(file) ? file : nil
    }
    func executable(_ path: String) -> Bool { program(absolute(path)) != nil || volumeProgram(absolute(path)) != nil }

    /// The ELF at the volume file `file`, read into memory of this domain, loaded into a new domain.
    func loadVolume(_ file: String) throws(Status) -> Spawned {
        var bytes: [UInt8] = []
        do throws(FSError) {
            let fd = try FS.open(file)
            while true { let chunk = try FS.read(fd, max: 16384); if chunk.isEmpty { break }; bytes += chunk }
            FS.close(fd)
        } catch { throw Status.invalid }
        let pages = UInt64((bytes.count + 4095) / 4096)
        let memory = try Memory.create(pages: max(pages, 1))
        let at = try Memory.map(memory, length: max(pages, 1) * 4096, Prot.read | Prot.write)
        var i = 0
        while i < bytes.count { store8(at + UInt64(i), UInt64(bytes[i])); i += 1 }
        defer { try? Memory.unmap(at, length: max(pages, 1) * 4096) }
        return try Spawn.load(elfAt: at, me: Process.own, sched: Process.sched, authority: 1)
    }

    func start(_ path: String, _ argv: [String], fds: [Int32: RcStream], environment: [String]) -> RcJob? {
        let name = program(absolute(path)) ?? volumeProgram(absolute(path))
        guard let name else { return nil }
        do throws(Status) {
            let child = program(absolute(path)) != nil ? try Spawn.load(bootfs, name, me: Process.own, sched: Process.sched, authority: 1) : try loadVolume(name)
            var block = StartupBuilder()
            block.args = argv
            var i: UInt32 = 0
            for m in FS.mounts {
                block.names.append(m.path.isEmpty ? "/" : "/" + m.path.joined(separator: "/"))
                block.add(HandleType.nsDir, argument: i, raw: try child.give(m.handle, rights: Rights.call.bits | Rights.grant.bits))
                i += 1
            }
            try child.start(block)
            return ProgramJob(child)
        } catch {
            Log.write("athanor: rc: can't start " + name + ": status " + String(error.rawValue) + "\n")
            return nil
        }
    }

    func changeDirectory(_ path: String) -> Bool {
        let p = absolute(path)
        guard FS.isDirectory(p) else { return false }
        cwd = p
        return true
    }
    var directory: String { cwd }
    func list(_ directory: String) -> [String]? { try? FS.list(absolute(directory)) }
    func attributes(_ path: String) -> [(name: String, value: AttributeText)]? { nil }
    func setAttribute(_ path: String, _ name: String, _ value: AttributeText?) -> Bool { false }
}

func run(_ startup: UInt64) throws(Status) -> UInt64 {
    var started = try Startup.run(at: startup)
    var i = 0
    while i < started.names.count {
        if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try FS.mount(started.names[i], h) }
        i += 1
    }
    guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
    let bootfs = try Bootfs.map(image.release(), me: Process.own)
    let system = AthanorSystem(bootfs: bootfs)
    let shell = Rc(system: system, arguments: [])
    shell.variables["path"] = ["/bin"]
    let console: [Int32: RcStream] = [0: Console(), 1: Console(), 2: Console()]
    let args = started.args
    if args.count >= 3, NodeIPC.same(args[1], "-c") {
        if shell.run(args[2], fds: console) { shell.end() }
    } else if args.count >= 2 {
        if shell.run(file: args[1], arguments: Array(args.dropFirst(2)), fds: console) { shell.end() }
    } else {
        // Interactive: a prompt, a line from the terminal's dev/cons, run; the end of input ends rc. (A line a time: a command that goes over lines is not read.)
        shell.interactive = true
        var running = true
        while running {
            FS.writeConsole(Array("% ".utf8))
            guard let line = FS.readConsole(), !line.isEmpty else { break }
            running = shell.run(String(decoding: line, as: UTF8.self), fds: console)
        }
        shell.end()
    }
    if !shell.succeeded { Log.write("athanor: rc: status '" + shell.status + "'\n") }
    return shell.succeeded ? 0 : 1
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(startup) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code)
}
