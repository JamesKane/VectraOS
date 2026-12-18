// [BM] The launcher: reads the manifests in bootfs (`athanor/manifests/*`, Directives lines), orders the services by what they mount, starts each
// in a domain of its own with only what its manifest grants, and ends the launch when the service marked `until` ends, with that service's
// exit code, after ending every other service. A manifest error stops the launch with its file and line.
//
//   service NAME        first: the service's name        program FILE   the bootfs file it runs        arg WORD     an argument after the name
//   export              it serves a Node tree: its endpoint is made here, the program gets the serving end, others the calling end
//   mount PATH SERVICE  the service's tree is mounted at PATH in its namespace (the service starts first)
//   authority N         the domain authority bits (1 log, 2 mint-exec, 4 hardware); at most the launcher's own, 1 if missing
//   stack PAGES         stack pages (lazily filled), 4 if missing        bootfs / log   the boot image or the system log, read only
//   until               its end ends the launch
import Sys
import Directives

let known: [StaticString] = ["service", "program", "arg", "export", "mount", "authority", "stack", "bootfs", "log", "until"]

struct Mount { var path: String; var service: String; var line: Int }

struct Manifest {
    var file: String
    var service = ""
    var program = ""
    var args: [String] = []
    var exports = false
    var mounts: [Mount] = []
    var authority: UInt64 = 1
    var stack: UInt64 = 4
    var wantsBootfs = false
    var wantsLog = false
    var until = false
}

struct Running {
    var manifest: Int
    var domain: UInt64 = 0
    var endpoint: UInt64 = 0          // the service's endpoint (the launcher's handle, REPLY|MANAGE|CALL|GRANT)
}

func number(_ text: String) -> UInt64? {
    var n: UInt64 = 0
    var any = false
    for b in text.utf8 { guard b >= 0x30 && b <= 0x39 else { return nil }; n = n * 10 + UInt64(b - 0x30); any = true }
    return any ? n : nil
}

func parse(_ bytes: [UInt8], file: String) throws(DirectiveError) -> Manifest {
    let directives = try Directives.read(bytes, file: file, known: known)
    var m = Manifest(file: file)
    for d in directives {
        let a = d.arguments
        func need(_ n: Int) throws(DirectiveError) { if a.count != n { throw DirectiveError("\(file):\(d.line): '\(d.name)' takes \(n) words") } }
        if d.is("service") { try need(1); m.service = a[0] }
        else if d.is("program") { try need(1); m.program = a[0] }
        else if d.is("arg") { m.args.append(Directives.join(a[...])) }
        else if d.is("export") { try need(0); m.exports = true }
        else if d.is("mount") { try need(2); m.mounts.append(Mount(path: a[0], service: a[1], line: d.line)) }
        else if d.is("authority") { try need(1); guard let n = number(a[0]), n < 8 else { throw DirectiveError("\(file):\(d.line): authority is 0 to 7") }; m.authority = n }
        else if d.is("stack") { try need(1); guard let n = number(a[0]), n >= 4, n <= 1024 else { throw DirectiveError("\(file):\(d.line): stack is 4 to 1024 pages") }; m.stack = n }
        else if d.is("bootfs") { try need(0); m.wantsBootfs = true }
        else if d.is("log") { try need(0); m.wantsLog = true }
        else if d.is("until") { try need(0); m.until = true }
    }
    if m.service.isEmpty { throw DirectiveError("\(file):1: no service") }
    if m.program.isEmpty { throw DirectiveError("\(file):1: service \(m.service) has no program") }
    return m
}

/// The services in start order: each after every service it mounts, else in file order. nil if two wait on each other or one names a service
/// the image does not have (the second value then says which).
func order(_ all: [Manifest]) -> (list: [Int], problem: String?) {
    var done: [Int] = [], placed = [Bool](repeating: false, count: all.count)
    func index(_ name: String) -> Int? { var i = 0; while i < all.count { if same(all[i].service, name) { return i }; i += 1 }; return nil }
    for m in all { for k in m.mounts where index(k.service) == nil { return ([], "\(m.file):\(k.line): no service '\(k.service)'") } }
    while done.count < all.count {
        var progressed = false, i = 0
        while i < all.count {
            if !placed[i] {
                var ready = true
                for k in all[i].mounts { if let j = index(k.service), !placed[j] { ready = false; break } }
                if ready { placed[i] = true; done.append(i); progressed = true }
            }
            i += 1
        }
        if !progressed { return ([], "services mount each other in a cycle") }
    }
    return (done, nil)
}

nonisolated(unsafe) var exitSet: UInt64 = 0
nonisolated(unsafe) var exitEvents: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

func exitCode(of domain: UInt64) -> UInt64 {
    if exitSet == 0 { let s = sys(Call.waitsetCreate); if s.status != 0 { return 0xdead }; exitSet = s.r1 }
    if sys(Call.waitsetWatch, exitSet, domain, 1, domain).status != 0 { return 0xdead }
    while true {
        let info = sys(Call.domainInfo, domain)
        if info.status == 0, info.r1 == 2 { _ = sys(Call.waitsetWatch, exitSet, domain, 0, 0); return info.r2 }
        _ = sys(Call.waitsetWait, exitSet, address(of: &exitEvents), 1, 0)
    }
}

func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

func say(_ text: String) { Log.write("athanor: launcher: " + text + "\n") }

func run(_ started: inout Started) throws -> UInt64 {
    guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
    let imageRaw = image.release()
    let bootfs = try Bootfs.map(imageRaw, me: Process.own)
    let logRaw = started.take(HandleType.log)?.release() ?? 0
    var all: [Manifest] = []
    for f in bootfs.files(prefix: "athanor/manifests/") {
        do throws(DirectiveError) { all.append(try parse(bootfs.bytes(offset: f.offset, length: f.length), file: f.name)) }
        catch { say("\(error)"); return 0xe010 }
    }
    let (list, problem) = order(all)
    if let problem { say(problem); return 0xe011 }
    say("starting \(list.count) services")
    var running: [Running] = []
    var untilAt = -1
    for i in list {
        let m = all[i]
        var r = Running(manifest: i)
        let child: Spawned
        do throws(Status) { child = try Spawn.load(bootfs, m.program, me: Process.own, sched: Process.sched, authority: m.authority, stackPages: m.stack) }
        catch { say("\(m.service): can't load \(m.program) (status \(error.rawValue))"); return 0xe020 }
        r.domain = child.domain
        var block = StartupBuilder()
        block.args = [m.service] + m.args
        do throws(Status) {
            var served: UInt64 = 0
            if m.exports {
                let ep = sys(Call.endpointCreate); try ep.check()
                r.endpoint = ep.r1
                served = try child.give(ep.r1, rights: Rights.reply.bits | Rights.manage.bits)
            }
            for k in m.mounts {
                var j = 0
                while j < running.count { if same(all[running[j].manifest].service, k.service) { break }; j += 1 }
                guard j < running.count, running[j].endpoint != 0 else { say("\(m.file):\(k.line): '\(k.service)' exports no tree"); return 0xe012 }
                block.mount(k.path, raw: try child.give(running[j].endpoint, rights: Rights.call.bits | Rights.grant.bits))
            }
            if m.wantsBootfs { block.add(HandleType.bootfs, raw: try child.give(imageRaw, rights: 1 << 8)) }
            if m.wantsLog && logRaw != 0 { block.add(HandleType.log, raw: try child.give(logRaw, rights: 1 << 8)) }
            if served != 0 { block.add(HandleType.user0, raw: served) }
            try child.start(block)
        } catch { say("\(m.service): can't start (status \(error.rawValue))"); return 0xe021 }
        say("started \(m.service)")
        if m.until { untilAt = running.count }
        running.append(r)
    }
    if untilAt < 0 { say("no service is marked until"); return 0xe013 }
    let code = exitCode(of: running[untilAt].domain)
    var k = running.count - 1
    while k >= 0 {
        if k != untilAt { _ = sys(Call.domainKill, running[k].domain, 0x5a); _ = exitCode(of: running[k].domain) }
        k -= 1
    }
    say("\(all[running[untilAt].manifest].service) ended with \(code)")
    return code
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do {
        var started = try Startup.run(at: startup)
        code = try run(&started)
    } catch { code = 0xe000 }
    Process.exit(code)
}
