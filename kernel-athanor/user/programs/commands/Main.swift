// [BM] commands: the shell's file commands (ls cat mkdir rm cp mv touch sleep) as one program, installed in the boot image under each name; the
// command is argv[0] (rc passes the name as typed). They work through the program's namespace (FDIO) and print to the console. Messages follow
// Plan 9's words; the exit status is 0 or 1. No flags but `ls -l` (names, one a line, with a `d` for a directory) and `rm -r`.
import FDIO
import IPC
import Node

func say(_ text: String) { FS.writeConsole(Array(text.utf8)) }

func word(_ e: FSError) -> String {
    switch e {
    case .notFound: return "file does not exist"
    case .notDirectory: return "not a directory"
    case .isDirectory: return "is a directory"
    case .badDescriptor: return "bad descriptor"
    case .io: return "i/o error"
    case .noMount: return "no file system there"
    }
}

func absolute(_ path: String, _ pwd: String) -> String {
    if path.utf8.first == UInt8(ascii: "/") { return path }
    return pwd.utf8.last == UInt8(ascii: "/") ? pwd + path : pwd + "/" + path
}

func contents(_ path: String) throws(FSError) -> [UInt8] { try FS.readFile(path) }

/// POSIX cksum's CRC of `bytes`: the polynomial 0x04C11DB7, then the length's bytes, low first, and the complement.
func crc(_ bytes: [UInt8]) -> UInt32 {
    var table = [UInt32](repeating: 0, count: 256)
    for i in 0..<256 {
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = c & 0x8000_0000 != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        table[i] = c
    }
    var c: UInt32 = 0
    for b in bytes { c = (c << 8) ^ table[Int((c >> 24) ^ UInt32(b))] }
    var n = bytes.count
    while n != 0 { c = (c << 8) ^ table[Int((c >> 24) ^ UInt32(n & 0xff))]; n >>= 8 }
    return ~c
}

func baseName(_ path: String) -> String {
    var last = path
    var i = path.startIndex
    var from = path.startIndex
    while i < path.endIndex { if path[i] == "/" { from = path.index(after: i) }; i = path.index(after: i) }
    last = String(path[from...])
    return last
}

func removeAll(_ path: String) throws(FSError) {
    if FS.isDirectory(path) {
        for name in try FS.list(path) { try removeAll(path + "/" + name) }
    }
    try FS.remove(path)
}

func run(_ startup: UInt64) throws(Status) -> UInt64 {
    let started = try Startup.run(at: startup)
    var i = 0
    while i < started.names.count {
        if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try FS.mount(started.names[i], h) }
        i += 1
    }
    guard let argv0 = started.args.first else { return 1 }
    let name = baseName(argv0)
    var args = Array(started.args.dropFirst())
    let pwd = "/"
    var flags: [String] = []
    while let f = args.first, f.utf8.first == UInt8(ascii: "-"), f.utf8.count > 1 { flags.append(f); args.removeFirst() }
    var failed = false
    func fail(_ path: String, _ e: FSError) { say(name + ": " + path + ": " + word(e) + "\n"); failed = true }
    switch name {
    case "cat":
        for a in args {
            do throws(FSError) { say(String(decoding: try contents(absolute(a, pwd)), as: UTF8.self)) } catch { fail(a, error) }
        }
    case "cksum":                                               // cksum FILE ...: POSIX cksum's `CRC SIZE FILE` for each
        for a in args {
            do throws(FSError) { let data = try contents(absolute(a, pwd)); say(String(crc(data)) + " " + String(data.count) + " " + a + "\n") } catch { fail(a, error) }
        }
    case "ls":
        let long = flags.contains("-l")
        for a in args.isEmpty ? ["."] : args {
            let p = a == "." ? pwd : absolute(a, pwd)
            do throws(FSError) {
                if FS.isDirectory(p) {
                    for n in try FS.list(p).sorted() { say((long ? (FS.isDirectory(p + "/" + n) ? "d " : "- ") : "") + n + "\n") }
                } else if FS.exists(p) { say(a + "\n") } else { throw .notFound }
            } catch { fail(a, error) }
        }
    case "mkdir":
        for a in args { do throws(FSError) { try FS.makeDirectory(absolute(a, pwd)) } catch { fail(a, error) } }
    case "touch":
        for a in args { let p = absolute(a, pwd); if !FS.exists(p) { do throws(FSError) { try FS.writeFile(p, []) } catch { fail(a, error) } } }
    case "rm":
        let all = flags.contains("-r")
        for a in args {
            let p = absolute(a, pwd)
            do throws(FSError) { if all { try removeAll(p) } else { try FS.remove(p) } } catch { fail(a, error) }
        }
    case "cp", "mv":
        guard args.count >= 2 else { say("usage: " + name + " from ... to\n"); return 1 }
        let to = absolute(args[args.count - 1], pwd)
        let toDirectory = FS.isDirectory(to)
        guard args.count == 2 || toDirectory else { say(name + ": " + args[args.count - 1] + ": not a directory\n"); return 1 }
        for a in args.dropLast() {
            let from = absolute(a, pwd)
            let target = toDirectory ? to + "/" + baseName(from) : to
            do throws(FSError) {
                try FS.writeFile(target, try contents(from))
                if name == "mv" { try FS.remove(from) }
            } catch { fail(a, error) }
        }
    case "ps":
        do throws(FSError) { say(String(decoding: try contents("/svc/launcher/status"), as: UTF8.self)) } catch { fail("/svc/launcher/status", error) }
    case "kill":
        for a in args { do throws(FSError) { try FS.writeNode("/svc/launcher/ctl", Array(("kill " + a).utf8)) } catch { fail(a, error) } }
    case "start":
        for a in args { do throws(FSError) { try FS.writeNode("/svc/launcher/ctl", Array(("start " + a).utf8)) } catch { fail(a, error) } }
    case "reboot", "poweroff":
        do throws(FSError) { try FS.writeNode("/svc/launcher/ctl", Array((name == "reboot" ? "reboot" : "off").utf8)) } catch { fail("/svc/launcher/ctl", error) }
    case "warmboot":                                            // warmboot [KERNEL BOOTFS [OPTION ...]]: `-` for a file is this boot image's own
        var line = "warmboot"
        var at = 0
        let kernelPath = args.count > 0 ? args[0] : "-", bootfsPath = args.count > 1 ? args[1] : "-"
        do throws(FSError) {
            if kernelPath != "-" { try FS.writeNodeAll("/svc/launcher/warm/kernel", try contents(absolute(kernelPath, pwd))) }
            if bootfsPath != "-" { try FS.writeNodeAll("/svc/launcher/warm/bootfs", try contents(absolute(bootfsPath, pwd))) }
        } catch { fail("/svc/launcher/warm", error) }
        at = 2
        while at < args.count { line += " " + args[at]; at += 1 }
        say("warmboot: handing over")
        do throws(FSError) { try FS.writeNode("/svc/launcher/ctl", Array(line.utf8)) } catch { fail("/svc/launcher/ctl", error) }
    case "log":
        do throws(FSError) {
            let fd = try FS.open("/mnt/console/kprint")
            while true { let chunk = try FS.read(fd, max: 4096); if chunk.isEmpty { break }; say(String(decoding: chunk, as: UTF8.self)) }
        } catch { fail("/mnt/console/kprint", error) }
    case "plumb":
        var port = "", type = "text", attributes = "", directory = pwd
        var words = Array(started.args.dropFirst())
        while let f = words.first, f.utf8.count == 2, f.utf8.first == UInt8(ascii: "-"), words.count >= 2 {
            let v = words[1]
            switch f {
            case "-d": port = v
            case "-t": type = v
            case "-a": attributes = v
            case "-w": directory = v
            default: say("usage: plumb [-d port] [-t type] [-a attributes] [-w directory] data ...\n"); return 1
            }
            words.removeFirst(2)
        }
        if words.isEmpty { say("usage: plumb [-d port] [-t type] [-a attributes] [-w directory] data ...\n"); return 1 }
        var data = words[0]
        for w in words.dropFirst() { data += " " + w }
        let message = "plumb\n\(port)\n\(directory)\n\(type)\n\(attributes)\n\(data.utf8.count)\n" + data
        do throws(FSError) { try FS.writeNode("/mnt/plumb/send", Array(message.utf8)) } catch {
            say("plumb: nothing takes " + data + "; no program is listening for it\n"); failed = true
        }
    case "date":
        // `date` prints the time, UTC, as `2026-12-19 14:03:09 UTC`; `date -u` the same, `date -n` the seconds since 1970. The machine's clock is
        // firmware's as the loader read it at boot; a machine with none counts from its boot.
        let now = Clock.realtime() / 1_000_000_000
        if args.first == "-n" { say(String(now) + "\n"); return 0 }
        let days = now / 86400, rest = now % 86400
        // Civil date from days since 1970 (Hinnant's algorithm).
        let z = days + 719468, era = z / 146097, doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func two(_ v: Int64) -> String { v < 10 ? "0" + String(v) : String(v) }
        say(String(year) + "-" + two(month) + "-" + two(day) + " " + two(rest / 3600) + ":" + two(rest / 60 % 60) + ":" + two(rest % 60) + " UTC\n")
    case "sleep":
        var seconds: Int64 = 0
        for b in (args.first ?? "0").utf8 { guard b >= 48, b <= 57 else { say("usage: sleep seconds\n"); return 1 }; seconds = seconds * 10 + Int64(b - 48) }
        sleep(until: Clock.monotonic() + seconds * 1_000_000_000)
    case "trace":                                                  // trace SECONDS DIR [hz N] [pages N]: the kernel's samples of what runs
        guard args.count >= 2, let seconds = Int64(args[0]), seconds >= 0 else { say("usage: trace seconds dir [hz n] [pages n]\n"); return 1 }
        let dir = absolute(args[1], pwd)
        var line = "start"
        for a in args.dropFirst(2) { line += " " + a }
        do throws(FSError) { try FS.writeNode("/svc/launcher/trace/ctl", Array(line.utf8)) } catch { fail("trace: start", error); return 1 }
        say("trace: recording\n")
        sleep(until: Clock.monotonic() + seconds * 1_000_000_000)
        do throws(FSError) { try FS.writeNode("/svc/launcher/trace/ctl", Array("stop".utf8)) } catch { fail("trace: stop", error); return 1 }
        for (from, to) in [("kernel.trace", "kernel.trace"), ("procs", "procs")] {
            let data: [UInt8]
            do throws(FSError) { data = try contents("/svc/launcher/trace/" + from) } catch { fail("/svc/launcher/trace/" + from, error); return 1 }
            do throws(FSError) { try FS.writeFile(dir + "/" + to, data) } catch { fail(dir + "/" + to, error); return 1 }
        }
        say("trace: copied to " + dir + "\n")
    default:
        say(name + ": not a command\n")
        return 1
    }
    return failed ? 1 : 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { code = try run(startup) } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
