// [BM] The launcher: reads the manifests in bootfs (`athanor/manifests/*`, Directives lines), orders the services by what they mount, starts each
// in a domain of its own with only what its manifest grants, and ends the launch when the service marked `until` ends, with that service's
// exit code, after ending every other service. A manifest error stops the launch with its file and line.
//
//   service NAME        first: the service's name        program FILE   the bootfs file it runs        arg WORD     an argument after the name
//   export              it serves a Node tree: its endpoint is made here, the program gets the serving end, others the calling end
//   mount PATH SERVICE  the service's tree is mounted at PATH in its namespace (the service starts first)
//   authority N         the domain authority bits (1 log, 2 mint-exec), 1 if missing; never hardware: the launcher is the bus manager
//   device MATCH...     the PCI functions it is handed (pci(3)): `VVVV:DDDD` or `class=CCSSPP`, each matching function's windows, line and stream
//   framebuffer         it is handed the boot framebuffer's window
//   stack PAGES         stack pages (lazily filled), 4 if missing        bootfs / log   the boot image or the system log, read only
//   restart POLICY      never (the default), on-failure or always; 5 ends within 30 seconds leave it failed
//   priority N          the service's threads run at priority N (0 to 255) on a context of its own; without it, on the launcher's (5)
//   until               its end ends the launch
import Sys
import Directives
import IPC
import Node
import DevMgrPCI
import Loader

let known: [StaticString] = ["service", "program", "arg", "export", "mount", "authority", "stack", "restart", "bootfs", "log", "until", "app", "priority", "device", "framebuffer"]

struct Mount { var path: String; var service: String; var create: Bool; var line: Int }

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
    var app = ""                       // not empty: started by `ctl start`, listed in `apps` under this label
    var restart = 0                    // 0 never, 1 on-failure, 2 always
    var priority: UInt64? = nil        // its own context's priority; nil: the launcher's context
    var devices: [DeviceMatch] = []    // the PCI functions it is handed
    var framebuffer = false            // it is handed the boot framebuffer
}

struct Running {
    var manifest: Int
    var domain: UInt64 = 0
    var endpoint: UInt64 = 0          // the service's endpoint (the launcher's handle, REPLY|MANAGE|CALL|GRANT)
    var starts: UInt64 = 0            // how many times it has been started: the epoch of its badges
    var state = 0                     // 0 running, 1 ended for good, 2 left failed, 3 an until service that ended, 4 an app not started
    var times: [UInt64] = []          // when it ended, within the restart window
    var sched: UInt64 = 0             // the context of its `priority`, made the first time and kept across restarts (0: the launcher's)
    var faultBadge: UInt64 = 0        // the badge its faults come with, made the first time and kept across restarts
    var grant: DeviceGrant? = nil     // what it was handed of the hardware, ended when its domain ends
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
        else if d.is("mount") {
            let create = a.count == 3 && same(a[2], "create")
            if !create { try need(2) }
            m.mounts.append(Mount(path: a[0], service: a[1], create: create, line: d.line))
        }
        else if d.is("authority") { try need(1); guard let n = number(a[0]), n < 4 else { throw DirectiveError("\(file):\(d.line): authority is 0 to 3 (devices are handed over by 'device' and 'framebuffer')") }; m.authority = n }
        else if d.is("device") {
            if a.isEmpty { throw DirectiveError("\(file):\(d.line): 'device' takes VVVV:DDDD or class=CCSSPP") }
            for w in a { guard let match = DeviceMatch.parse(w) else { throw DirectiveError("\(file):\(d.line): '\(w)' is not VVVV:DDDD or class=CCSSPP") }; m.devices.append(match) }
        }
        else if d.is("framebuffer") { try need(0); m.framebuffer = true }
        else if d.is("stack") { try need(1); guard let n = number(a[0]), n >= 4, n <= 1024 else { throw DirectiveError("\(file):\(d.line): stack is 4 to 1024 pages") }; m.stack = n }
        else if d.is("restart") { try need(1); if same(a[0], "never") { m.restart = 0 } else if same(a[0], "on-failure") { m.restart = 1 } else if same(a[0], "always") { m.restart = 2 } else { throw DirectiveError("\(file):\(d.line): restart is never, on-failure or always") } }
        else if d.is("bootfs") { try need(0); m.wantsBootfs = true }
        else if d.is("log") { try need(0); m.wantsLog = true }
        else if d.is("until") { try need(0); m.until = true }
        else if d.is("priority") { try need(1); guard let n = number(a[0]), n < 256 else { throw DirectiveError("\(file):\(d.line): priority is 0 to 255") }; m.priority = n }
        else if d.is("app") { if a.isEmpty { throw DirectiveError("\(file):\(d.line): 'app' takes a label") }; m.app = Directives.join(a[...]) }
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
    for m in all { for k in m.mounts where index(k.service) == nil && !same(k.service, "launcher") { return ([], "\(m.file):\(k.line): no service '\(k.service)'") } }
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

final class Launch {
    var all: [Manifest] = []
    var running: [Running] = []
    let lock = Lock()
    var tree: UInt64 = 0                // the launcher's own endpoint: /svc/launcher
    var faults: UInt64 = 0              // the endpoint every service's faults are calls on (badge: its slot + 1)
    /// The images a warm boot takes from the tree (`warm/kernel`, `warm/bootfs`): lazily filled Memory mapped here, and how much of each was written.
    var warmKernel: (at: UInt64, size: UInt64) = (0, 0)
    var warmBootfs: (at: UInt64, size: UInt64) = (0, 0)
    var traceMemory: UInt64 = 0         // the sampler's region (Memory handle), mapped read only at traceAt
    var traceAt: UInt64 = 0
    var traceSize: UInt64 = 0
    var traceHz: UInt64 = 0
    var crashes: [CrashRecord] = []     // the records of the faults, the last 32, oldest first (earlier boots' from /data first)
    var crashCount = 0
    var thisBoot: UInt64 = 0            // the volume's boot count (its `boot-count`), once the crash keeper has read it; 0 before
    var crashSignal: UInt64 = 0         // raised for the crash keeper when a record is added (bit 0)
    var bootfs: Bootfs
    var imageRaw: UInt64
    var code: SharedCode                // the code of the PIEs and libraries started from the boot image, one copy of each
    var logRaw: UInt64
    var bus: BusManager? = nil          // the launcher is the bus manager: the root lease's one holder in the launch
    init(bootfs: Bootfs, imageRaw: UInt64, logRaw: UInt64) throws(Status) {
        self.bootfs = bootfs; self.imageRaw = imageRaw; self.logRaw = logRaw
        code = try SharedCode(image: imageRaw)
    }

    func slot(_ service: String) -> Int? {
        var j = 0
        while j < running.count { if same(all[running[j].manifest].service, service) { return j }; j += 1 }
        return nil
    }

    /// Starts running[at]'s service (a new domain; its endpoint, if it exports one, is made the first time and kept, so what others hold
    /// stays valid). Returns a nonzero launcher code if it can't.
    func start(_ at: Int) -> UInt64 {
        let m = all[running[at].manifest]
        if let p = m.priority, running[at].sched == 0 {                                       // fixed, quantum 2 ticks, unlimited: as the launcher's own
            let made = sys(Call.schedCreate, 0, p, 2, 0, 0)
            if made.status != 0 { say("\(m.service): can't make its scheduling context (status \(made.status))"); return 0xe022 }
            running[at].sched = made.r1
        }
        let sched = running[at].sched != 0 ? running[at].sched : Process.sched
        let child: Spawned
        // A PIE goes through the loader (user/lib/loader), with the libraries it needs from lib/; a fixed-address program through Sys.
        if let file = bootfs.find(m.program), unsafe Program.isPIE(RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(bootfs.base + file.offset))!, byteCount: Int(file.length))) {
            do throws(LoadFailure) { child = try Program.load(bootfs, m.program, shared: code, me: Process.own, sched: sched, authority: m.authority, stackPages: m.stack) }
            catch { say("\(m.service): can't load: \(error.message) (status \(error.status.rawValue))"); return 0xe020 }
        } else {
            do throws(Status) { child = try Spawn.load(bootfs, m.program, me: Process.own, sched: sched, authority: m.authority, stackPages: m.stack) }
            catch { say("\(m.service): can't load: \(m.program) (status \(error.rawValue))"); return 0xe020 }
        }
        if running[at].domain != 0 {                                                          // the one that ended: its slot in the kernel goes with this
            if watchSet != 0 { _ = sys(Call.waitsetWatch, watchSet, running[at].domain, 0, 0) }
            _ = sys(Call.capClose, running[at].domain)
        }
        running[at].domain = child.domain
        if faults != 0 {
            if running[at].faultBadge == 0 { let badge = sys(Call.badgeMint, faults, UInt64(at + 1)); if badge.status == 0 { running[at].faultBadge = badge.r1 } }
            if running[at].faultBadge != 0 { _ = sys(Call.faultBind, child.domain, running[at].faultBadge) }
        }
        var block = StartupBuilder()
        block.args = [m.service] + m.args
        running[at].starts += 1
        block.add(HandleType.epoch, raw: running[at].starts)
        do throws(Status) {
            var served: UInt64 = 0
            if m.exports {
                if running[at].endpoint == 0 { let ep = sys(Call.endpointCreate); try ep.check(); running[at].endpoint = ep.r1 }
                served = try child.give(running[at].endpoint, rights: Rights.reply.bits | Rights.manage.bits)
            }
            for k in m.mounts {
                if same(k.service, "launcher") { try mount(tree, k, &block, child); continue }
                guard let j = slot(k.service), running[j].endpoint != 0 else { say("\(m.file):\(k.line): '\(k.service)' exports no tree"); return 0xe012 }
                try mount(running[j].endpoint, k, &block, child)
            }
            if m.wantsBootfs { block.add(HandleType.bootfs, raw: try child.give(imageRaw, rights: (1 << 8) | Rights.grant.bits)) }
            if m.wantsLog && logRaw != 0 { block.add(HandleType.log, raw: try child.give(logRaw, rights: 1 << 8)) }
            if served != 0 { block.add(HandleType.user0, raw: served) }
            if !m.devices.isEmpty || m.framebuffer {                                            // after the mounts: their arguments count `names` from 0
                guard let bus else { say("\(m.service): no hardware lease to hand devices from"); return 0xe023 }
                running[at].grant = try bus.grant(m.devices, framebuffer: m.framebuffer, to: child.domain, into: &block)
            }
            try child.start(block)
        } catch { endGrant(at); say("\(m.service): can't start (status \(error.rawValue))"); return 0xe021 }
        return 0
    }

    /// The tree served at `endpoint` (kept here) where `k` says in the namespace of `child`.
    func mount(_ endpoint: UInt64, _ k: Mount, _ block: inout StartupBuilder, _ child: borrowing Spawned) throws(Status) {
        block.mount(k.path, raw: try child.give(endpoint, rights: Rights.call.bits | Rights.grant.bits), create: k.create)
    }

    /// What running[at] was handed of the hardware comes back: its functions quiet, its lease severed (every window, line and stream of it).
    func endGrant(_ at: Int) {
        guard let g = running[at].grant else { return }
        running[at].grant = nil
        if let bus, !bus.end(g) { say("\(all[running[at].manifest].service): its devices' lease did not clear") }
    }
}

extension Launch {
    /// A service left failed or ended for good: its endpoint is still held here, and a call on it would wait for ever. This thread answers each call
    /// as a session that has ended (`stale` to the caller, which a mount's reattach tries once and then reports), until the endpoint goes.
    func refuseCalls(on endpoint: UInt64) {
        let copy = sys(Call.capCopy, endpoint, Rights.reply.bits | Rights.manage.bits)
        guard copy.status == 0 else { return }
        _ = try? Thread.spawn {
            let handle = Handle(raw: copy.r1)
            var m = Message()
            while true {
                do throws(Status) {
                    let got = try Endpoint.receive(handle, into: &m)
                    if got.fromKernel { continue }
                    for h in tailHandles(m) { close(raw: h) }
                    m.count = 0; m.handleCount = 0
                    try Endpoint.reply(got.token, tag: 3, &m)                             // IPCTag.noSession
                } catch { if error == .revoked || error == .badHandle { return } }
            }
        }.release()
    }

    /// Whether the service at `at` answers on its tree: a helper thread attaches and stats the root, and this waits for that or for the service's
    /// domain to end first (a service that dies silent never answers; its dying drops the call). No time limit, as design 06 wants.
    func ready(_ at: Int) -> Bool {
        let (endpoint, domain) = lock.withLock { (running[at].endpoint, running[at].domain) }
        guard endpoint != 0 else { return true }
        let copy = sys(Call.capCopy, endpoint, Rights.call.bits | Rights.grant.bits)
        guard copy.status == 0 else { return false }
        let answered = Locked(0)
        _ = try? Thread.spawn {
            let h = Handle(raw: copy.r1)
            var client = NodeIPC.NodeClient(channel: h)
            do throws(NodeIPC.NodeClient.Failure) {
                _ = try client.stat(fields: 0)
                answered.withLock { $0 = 1 }
            } catch {
                // A refusal is an answer too.
                if case .remote = error { answered.withLock { $0 = 1 } } else { answered.withLock { $0 = 2 } }
            }
        }.release()
        while true {
            let v = answered.withLock { $0 }
            if v != 0 { return v == 1 }
            let info = sys(Call.domainInfo, domain)
            if info.status == 0, info.r1 == 2 { return false }
            sleep(until: Clock.monotonic() + 5_000_000)
        }
    }

    /// What the launch was handed of the hardware: the services given devices, the functions and framebuffers handed over, and how many
    /// services could take the root lease (none: a manifest cannot give the hardware authority).
    func hardwareText() -> String {
        var services = 0, functions = 0, framebuffers = 0, rooted = 0
        for r in running {
            if all[r.manifest].authority & 4 != 0 { rooted += 1 }
            guard let g = r.grant else { continue }
            services += 1; functions += g.functions.count; framebuffers += g.framebuffer ? 1 : 0
        }
        return "hardware: \(services) services handed \(functions) functions and \(framebuffers) framebuffers; \(rooted) services hold the root lease"
    }

    /// What the programs loaded so far share: the objects whose code was made, how often it was mapped, and whether it is sealed.
    func sharedText() -> String {
        let c = code.counts
        return "shared: the code of \(c.objects) objects (\(c.codePages) pages) mapped \(c.mappings) times into \(c.processes) programs, "
            + "\(c.filePages) read-only pages from the image, \(c.framesSpared) frames spared; " + (code.isSealed() ? "sealed" : "NOT SEALED")
    }

    /// `status`: a line a service: its name, its state, how many times it has started.
    func statusText() -> String {
        lock.withLock {
            var out = ""
            for r in running {
                let state = r.state == 0 ? "running" : (r.state == 1 ? "ended" : (r.state == 4 ? "idle" : "failed"))
                out += all[r.manifest].service + " " + state + " \(r.starts)\n"
            }
            return out
        }
    }

    /// `reboot` and `off`: every service is ended (none restarts), then firmware is asked through a Trap minted from the hardware lease for only
    /// the one function. Does not return when it works.
    func power(off: Bool) {
        guard let bus else { say("no hardware lease"); return }
        let trap = sys(Call.lease, 12, bus.root, off ? 4 : 2)
        guard trap.status == 0 else { say("no trap (status \(trap.status))"); return }
        say(off ? "powering off" : "rebooting")
        endServices()
        let r = sys(Call.lease, 13, trap.r1, off ? 2 : 1)
        say("firmware refused (status \(r.status))")
    }

    /// A write to `warm/kernel` or `warm/bootfs`: into a Memory made for it at the first (zero-filled as it is touched); a write at 0 starts the image over.
    func receive(_ image: inout (at: UInt64, size: UInt64), limit: UInt64, _ offset: UInt64, _ data: [UInt8]) -> NodeError? {
        guard offset + UInt64(data.count) <= limit else { return NodeError.invalid }
        return lock.withLock {
            if image.at == 0 {
                guard let m = try? Memory.create(pages: limit >> 12), let at = try? Memory.map(m, length: limit, Prot.read | Prot.write) else { return NodeError.io }
                _ = m.release()
                image.at = at
            }
            if offset == 0 { image.size = 0 }
            var i: UInt64 = 0
            for b in data { store8(image.at + offset + i, UInt64(b)); i += 1 }
            image.size = max(image.size, offset + UInt64(data.count))
            return nil
        }
    }

    /// Every service ended (none restarts), the last started first.
    func endServices() {
        var k = lock.withLock { running.count } - 1
        while k >= 0 {
            let domain: UInt64? = lock.withLock {
                guard running[k].state == 0 else { return nil }
                running[k].state = 1
                return running[k].domain
            }
            if let domain { _ = sys(Call.domainKill, domain, 0x4b); lock.withLock { endGrant(k) } }
            k -= 1
        }
    }

    /// `warmboot [COMMAND LINE]`: this boot image's kernel and bootfs replace the running ones, with the command line given (none: none). The kernel
    /// checks them before it stops anything, so a refusal leaves the system as it was; a start that works does not return.
    func warmBoot(_ cmdline: [UInt8]) {
        guard cmdline.count <= 3000 else { say("warmboot: command line too long"); return }
        guard let bus else { say("no hardware lease"); return }
        let trap = sys(Call.lease, 12, bus.root, 8)
        guard trap.status == 0 else { say("no trap (status \(trap.status))"); return }
        let (uploadedKernel, uploadedBootfs) = lock.withLock { (warmKernel, warmBootfs) }
        lock.withLock { warmKernel = (warmKernel.at, 0); warmBootfs = (warmBootfs.at, 0) }               // consumed: the next one starts empty
        var kernel: (offset: UInt64, length: UInt64)? = nil
        for f in bootfs.files(prefix: "athanor/kernel.elf") where same(f.name, "athanor/kernel.elf") { kernel = (f.offset, f.length) }
        let kernelLength = uploadedKernel.size > 0 ? uploadedKernel.size : (kernel?.length ?? 0)
        guard kernelLength > 0 else { say("warmboot: no athanor/kernel.elf in the boot image"); return }
        let kernelPages = (kernelLength + 4095) >> 12
        guard let staging = try? Memory.create(pages: 2 + (uploadedKernel.size > 0 ? 0 : kernelPages)),
              let at = try? Memory.map(staging, length: (2 + (uploadedKernel.size > 0 ? 0 : kernelPages)) << 12, Prot.read | Prot.write) else { say("warmboot: no memory"); return }
        var kernelAt = uploadedKernel.at
        if uploadedKernel.size == 0, let kernel {
            kernelAt = at + 8192
            var i: UInt64 = 0
            while i < kernel.length { store8(kernelAt + i, load8(bootfs.base + kernel.offset + i)); i += 1 }
        }
        let cmdAt = at + 4096
        var i: UInt64 = 0
        for b in cmdline { store8(cmdAt + i, UInt64(b)); i += 1 }
        store64(at, kernelAt); store64(at + 8, kernelLength)
        store64(at + 16, uploadedBootfs.size > 0 ? uploadedBootfs.at : bootfs.base); store64(at + 24, uploadedBootfs.size > 0 ? uploadedBootfs.size : bootfs.size)
        store64(at + 32, cmdAt); store64(at + 40, UInt64(cmdline.count))
        say("warm boot")
        endServices()
        if let pci = bus.pci {                                                           // no device writes into memory the new kernel will use
            for f in pci.functions where f.header == 0 { f.write(4, width: 2, f.read(4, width: 2) & ~4) }  // bus master off; a bridge's stays, for what the next boot starts
        }
        let r = sys(Call.lease, 13, trap.r1, 3, at)
        say("warm boot refused (status \(r.status))")
        _ = consume staging
    }

    /// The faults no thread handled, as calls: each is written down (service, kind, address, pc, sp, syndromes, flags) and its domain ended with
    /// the code 0x46; the supervision then does what the manifest says. The record is `crash` in the tree.
    func watchFaults() {
        var m = Message()
        let h = Handle(raw: faults)
        while true {
            do throws(Status) {
                let got = try Endpoint.receive(h, into: &m)
                if !got.fromKernel || m.count < 8 { continue }
                let slotIndex = Int(got.badge) - 1
                var name = "?"
                var starts: UInt64 = 0
                lock.withLock { if slotIndex >= 0, slotIndex < running.count { name = all[running[slotIndex].manifest].service; starts = running[slotIndex].starts } }
                func hex(_ v: UInt64) -> String { String(v, radix: 16) }
                let kinds = ["?", "unmapped", "protection", "bus", "illegal", "alignment", "other"]
                let kind = Int(m[1]) < kinds.count ? kinds[Int(m[1])] : "kind " + String(m[1])
                var record = "service \(name)\nstart \(starts)\nthread \(m[0])\nkind \(kind)\naddress 0x\(hex(m[2]))\npc 0x\(hex(m[3]))\nsp 0x\(hex(m[4]))\nsyndrome 0x\(hex(m[5])) 0x\(hex(m[6]))\nflags 0x\(hex(m[7]))\n"
                let domain: UInt64 = lock.withLock { slotIndex >= 0 && slotIndex < running.count ? running[slotIndex].domain : 0 }
                record += Launch.registers(domain: domain, thread: m[0])                    // the thread waits for the verdict: its registers are saved
                lock.withLock {
                    crashCount += 1
                    crashes.append(CrashRecord(boot: 0, n: UInt64(crashCount), body: record))
                    if crashes.count > 32 { crashes.removeFirst() }
                }
                if crashSignal != 0 { _ = sys(Call.signalRaise, crashSignal, 1) }
                say("\(name) faulted: \(kind) at 0x\(hex(m[2])), pc 0x\(hex(m[3]))")
                m.count = 1; m.handleCount = 0; m[0] = 0x46
                try Endpoint.reply(got.token, tag: 3, &m)                                  // end the domain with the code in word 0
            } catch { if error == .revoked || error == .badHandle { return } }
        }
    }

    /// `ctl`: `kill SERVICE` ends its domain; the manifest's restart policy then does what it says.
    func control(_ text: String) throws(NodeError) {
        let words = Directives.words(Array(text.utf8))
        if words.count == 1, same(words[0], "reboot") || same(words[0], "off") { power(off: same(words[0], "off")); return }
        if words.count >= 1, same(words[0], "warmboot") {
            var line: [UInt8] = []
            var w = 1
            while w < words.count { if w > 1 { line.append(0x20) }; line.append(contentsOf: Array(words[w].utf8)); w += 1 }
            warmBoot(line)
            return
        }
        if words.count == 2, same(words[0], "start") {
            let at: Int? = lock.withLock {
                guard let j = slot(words[1]), running[j].state == 4 || running[j].state == 1, !all[running[j].manifest].app.isEmpty else { return nil }
                running[j].state = 0
                return j
            }
            guard let at else { throw NodeError.notFound }
            if lock.withLock({ start(at) }) != 0 { lock.withLock { running[at].state = 1 }; throw NodeError.invalid }
            _ = sys(Call.waitsetWatch, watchSet, running[at].domain, 1, UInt64(at))
            say("started \(words[1])")
            return
        }
        guard words.count == 2, same(words[0], "kill") else { throw NodeError.invalid }
        let domain: UInt64? = lock.withLock {
            guard let j = slot(words[1]), running[j].state == 0 else { return nil }
            return running[j].domain
        }
        guard let domain else { throw NodeError.notFound }
        _ = sys(Call.domainKill, domain, 0x4b)
    }

    func serveTree(_ endpoint: consuming Handle) {
        guard let dispatcher = try? IPCDispatcher() else { say("no dispatcher"); return }
        let tree = NodeTree(dispatcher: dispatcher)
        tree.text("status", read: { self.statusText() })
        tree.text("apps", read: {
            self.lock.withLock {
                var out = ""
                for r in self.running where !self.all[r.manifest].app.isEmpty { out += self.all[r.manifest].service + "\t" + self.all[r.manifest].app + "\t" + (r.state == 0 ? "running" : "stopped") + "\tapp\n" }
                return out
            }
        })
        tree.text("crash", read: { self.lock.withLock { self.crashText() } })
        tree.text("ctl", read: { "" }, write: { text throws(NodeError) in try self.control(text) })
        tree.directory("trace")
        tree.text("trace/ctl", read: { "" }, write: { text throws(NodeError) in try self.traceControl(text) })
        tree.device("trace/kernel.trace", size: { self.lock.withLock { self.traceSize } },
                    read: { (offset, count) throws(NodeError) in self.traceRegion(offset, count) }, write: { (_, _) throws(NodeError) in throw .denied })
        tree.text("trace/procs", read: { self.traceProcesses() })
        tree.directory("warm")
        tree.device("warm/kernel", size: { self.lock.withLock { self.warmKernel.size } }, read: { (_, _) throws(NodeError) in [] },
                    write: { (offset, data) throws(NodeError) in if let e = self.receive(&self.warmKernel, limit: 64 << 20, offset, data) { throw e } })
        tree.device("warm/bootfs", size: { self.lock.withLock { self.warmBootfs.size } }, read: { (_, _) throws(NodeError) in [] },
                    write: { (offset, data) throws(NodeError) in if let e = self.receive(&self.warmBootfs, limit: 512 << 20, offset, data) { throw e } })
        do throws(Status) { try tree.serve(endpoint) } catch { say("can't serve its tree (status \(error.rawValue))"); return }
        dispatcher.run()
    }
}

nonisolated(unsafe) var watchSet: UInt64 = 0
nonisolated(unsafe) var superviseEvents: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

func run(_ started: Startup) throws -> UInt64 {
    guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
    let imageRaw = image.release()
    let bootfs = try Bootfs.map(imageRaw, me: Process.own)
    let logRaw = started.take(HandleType.log)?.release() ?? 0
    let l = try Launch(bootfs: bootfs, imageRaw: imageRaw, logRaw: logRaw)
    if let root = try? Lease.root() { l.bus = BusManager(root: root) }
    for f in bootfs.files(prefix: "athanor/manifests/") {
        do throws(DirectiveError) { l.all.append(try parse(bootfs.bytes(offset: f.offset, length: f.length), file: f.name)) }
        catch { say("\(error)"); return 0xe010 }
    }
    let (list, problem) = order(l.all)
    if let problem { say(problem); return 0xe011 }
    let own = sys(Call.endpointCreate)
    if own.status != 0 { return 0xe031 }
    l.tree = own.r1
    let serving = sys(Call.capCopy, own.r1, Rights.reply.bits | Rights.manage.bits)
    if serving.status != 0 { return 0xe032 }
    _ = try Thread.spawn { l.serveTree(Handle(raw: serving.r1)) }.release()
    let faultEndpoint = sys(Call.endpointCreate)
    if faultEndpoint.status == 0 { l.faults = faultEndpoint.r1; _ = try Thread.spawn { l.watchFaults() }.release() }
    say("starting \(list.count) services")
    var untilAt = -1, pending = 0
    // Apps are known before anything starts, so a service that starts one asks for something that is there.
    for i in list where !l.all[i].app.isEmpty {
        l.lock.lock(); l.running.append(Running(manifest: i)); l.running[l.running.count - 1].state = 4; l.lock.unlock()
        say("\(l.all[i].service) is an app: \(l.all[i].app)")
    }
    for i in list where l.all[i].app.isEmpty {
        l.lock.lock()
        l.running.append(Running(manifest: i))
        let at = l.running.count - 1
        let code = l.start(at)                                  // under the lock: the fault thread reads `running` meanwhile
        l.lock.unlock()
        if code != 0 { return code }
        if l.all[i].exports {
            let answers = l.ready(at)
            say(answers ? "\(l.all[i].service) answers" : "\(l.all[i].service) ended before it answered")
            // Ended for good before it answered (a service whose device is absent ends so): what mounts it, started next, is answered `stale`
            // at once rather than waiting on an endpoint nobody serves.
            if !answers, l.all[i].restart == 0, sys(Call.domainInfo, l.running[at].domain).r1 == 2 { l.lock.withLock { l.running[at].state = 1 }; l.refuseCalls(on: l.running[at].endpoint) }
            if answers, same(l.all[i].service, "taisced") { l.keepCrashes(on: l.running[at].endpoint) }      // before what mounts /data starts
        }
        say("started \(l.all[i].service)")
        if l.all[i].until { untilAt = at; pending += 1 }
    }
    if untilAt < 0 { say("no service is marked until"); return 0xe013 }
    l.lock.withLock { say(l.hardwareText()); if l.code.counts.processes > 0 { say(l.sharedText()) } }
    // Supervision: wait on every domain; an end is restarted as the manifest says (5 within 30 seconds, then left failed).
    let set = sys(Call.waitsetCreate)
    if set.status != 0 { return 0xe030 }
    var n = 0
    watchSet = set.r1
    while n < l.running.count { if l.running[n].state == 0 { _ = sys(Call.waitsetWatch, set.r1, l.running[n].domain, 1, UInt64(n)) }; n += 1 }
    var result: UInt64 = 0
    supervise: while true {
        var i = 0, acted = false
        l.lock.lock()
        while i < l.running.count {
            let info = sys(Call.domainInfo, l.running[i].domain)
            if l.running[i].state == 0, info.status == 0, info.r1 == 2 {
                acted = true
                l.endGrant(i)
                let m = l.all[l.running[i].manifest]
                let code = info.r2
                if m.until {                                                           // the launch ends when every `until` service has ended
                    l.running[i].state = 3
                    if code != 0 && result == 0 { result = code }
                    pending -= 1
                    say("\(m.service) ended with \(code)")
                    if pending == 0 { l.lock.unlock(); break supervise }
                    i += 1; continue
                }
                let wants = m.restart == 2 || (m.restart == 1 && code != 0)
                let now = Clock.now(), window = 30 * Clock.hz
                l.running[i].times.append(now)
                while let first = l.running[i].times.first, now - first > window { l.running[i].times.removeFirst() }
                if !wants { l.running[i].state = 1; say("\(m.service) exited \(code)"); if l.running[i].endpoint != 0 { l.refuseCalls(on: l.running[i].endpoint) }; continue }
                if l.running[i].times.count > 5 { l.running[i].state = 2; say("\(m.service) left failed: exited \(code), 5 restarts within 30 seconds"); if l.running[i].endpoint != 0 { l.refuseCalls(on: l.running[i].endpoint) }; continue }
                say("\(m.service) exited \(code), restarted")
                _ = sys(Call.waitsetWatch, set.r1, l.running[i].domain, 0, 0)
                if l.start(i) != 0 { l.running[i].state = 2; say("\(m.service) didn't restart"); continue }
                _ = sys(Call.waitsetWatch, set.r1, l.running[i].domain, 1, UInt64(i))
            }
            i += 1
        }
        l.lock.unlock()
        if !acted { _ = sys(Call.waitsetWait, set.r1, address(of: &superviseEvents), 1, 0) }
    }
    var k = l.running.count - 1
    while k >= 0 {
        if l.running[k].state == 0 { _ = sys(Call.domainKill, l.running[k].domain, 0x5a); _ = exitCode(of: l.running[k].domain) }
        l.endGrant(k)
        k -= 1
    }
    say("the launch ended with \(result)")
    return result
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do {
        let started = try Startup.run(at: startup)
        code = try run(started)
    } catch { code = 0xe000 }
    Process.exit(code: code)
}
