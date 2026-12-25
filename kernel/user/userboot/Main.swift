// [BM] userboot, in Embedded Swift: the first user program, loaded from bootfs by the kernel into a domain of its own with the LOG and
// MINT_EXEC authorities. Its first argument is its Domain handle and its second a Memory handle holding the bootfs image. It proves
// the floor in two stages and ends its domain with a step number as the exit code (0 for success):
//  1. a second thread in this domain faults; the fault arrives as a call on the fault endpoint, is answered ResumeAt, and the thread's
//     own call follows (also: the support page, the thread pointer, mem_create and vm_map for the thread's stack);
//  2. it starts two programs from bootfs in domains of their own: `hello` is given a startup block and exits with 7 through
//     a handle to its own domain; `crash` reads unmapped memory and the parent, which is its fault endpoint, kills its domain with 0x42.
// Before the launcher, it is the probes' bus manager (pci(3)): each driver probe is handed its devices alone, and its grant is ended when it
// ends; only hwprobe, the test of the lease operations themselves, is given the hardware authority.

import DevMgrPCI
import Sys

enum Step { static let ok: UInt64 = 0 }

// Memory the kernel reads and writes through its address: globals, so the compiler does not assume a call leaves them alone.
nonisolated(unsafe) var childEndpoint: UInt64 = 0
nonisolated(unsafe) var childTag: UInt64 = 0
nonisolated(unsafe) var threadCell: UInt64 = 0x7157
nonisolated(unsafe) var ipcBuffer: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
nonisolated(unsafe) var bootBase: UInt64 = 0
nonisolated(unsafe) var bootSize: UInt64 = 0

let faultAddress: UInt64 = 0x28_0000_0000
let threadWord: UInt64 = 0x7157
let childStack: UInt64 = 0x21_0000_0000                  // 4 GiB above the code: the stack of a started program (Sys.Spawned.stackBase)
let childStackPages: UInt64 = 64                           // lazily filled: 256 KiB, for the programs that draw
let rightGrant: UInt64 = 1, rightInspect: UInt64 = 4, rightKill: UInt64 = 1 << 8, rightCall: UInt64 = 1 << 8, rightReply: UInt64 = 1 << 9, rightManage: UInt64 = 16

func die(_ step: UInt64, _ domain: UInt64) -> Never { exit(domain, step) }

// MARK: bootfs and ELF

/// The file `name` in the bootfs image mapped at `bootBase`: its offset and length (the format of lib/loader's bootfs reader).
func bootfsFind(_ name: StaticString) -> (offset: UInt64, length: UInt64)? {
    guard bootSize >= 16, load32(bootBase) == 0xA56D_3FF9 else { return nil }
    let end = 16 + load32(bootBase + 4)
    var at: UInt64 = 16
    while at + 12 <= end {
        let nameLength = load32(bootBase + at), dataLength = load32(bootBase + at + 4), dataOffset = load32(bootBase + at + 8)
        guard nameLength >= 1 else { return nil }
        if Int(nameLength) - 1 == name.utf8CodeUnitCount {
            var same = true, i = 0
            while i < name.utf8CodeUnitCount { if load8(bootBase + at + 12 + UInt64(i)) != UInt64(unsafe name.utf8Start[i]) { same = false; break }; i += 1 }
            if same { return (dataOffset, dataLength) }
        }
        at += (12 + nameLength + 3) & ~3
    }
    return nil
}

struct Child { var domain: UInt64; var entry: UInt64; var me: UInt64; var sched: UInt64 }

/// Starts the program `name` from bootfs in a new domain, loaded and ready: `launch` gives it its startup block and its thread. A nonzero second
/// value is the step that failed (30 + the part).
func spawn(_ name: StaticString, me: UInt64, sched: UInt64, faults: UInt64, authority: UInt64 = 1) -> (Child, UInt64) {
    let none = Child(domain: 0, entry: 0, me: 0, sched: sched)
    startedName = []
    var c = 0
    while c < name.utf8CodeUnitCount { unsafe startedName.append(name.utf8Start[c]); c += 1 }
    if authority & 4 != 0 { rootHolders += 1 }
    guard let file = bootfsFind(name) else { return (none, 31) }
    let elf = bootBase + file.offset
    guard load32(elf) == 0x464c_457f, load8(elf + 4) == 2 else { return (none, 32) }
    let entry = load64(elf + 0x18), phoff = load64(elf + 0x20), phnum = load8(elf + 0x38) | load8(elf + 0x39) << 8
    let d = sys(Call.domainCreate, authority)                                 // 1 LOG, 2 MINT_EXEC
    if d.status != 0 { return (none, 33) }
    var p: UInt64 = 0
    while p < phnum {
        let ph = elf + phoff + p * 56
        p += 1
        if load32(ph) != 1 { continue }                                           // PT_LOAD
        let flags = load32(ph + 4), offset = load64(ph + 8), vaddr = load64(ph + 16), filesz = load64(ph + 32), memsz = load64(ph + 40)
        let lead = vaddr & 4095, pages = (lead + memsz + 4095) >> 12, length = pages << 12
        let wantsExec = flags & 1 != 0
        let prot = (flags & 4 != 0 ? Prot.read : 0) | (flags & 2 != 0 ? Prot.write : 0) | (wantsExec ? Prot.exec : 0)
        let mem = sys(Call.memCreate, pages, wantsExec ? 3 : 1)                    // eager, and executable where the segment is
        if mem.status != 0 { return (none, 34) }
        let mine = sys(Call.vmMap, me, mem.r1, 0, length, 0, Prot.read | Prot.write)
        if mine.status != 0 { return (none, 35) }
        var i: UInt64 = 0
        while i < filesz { store8(mine.r1 + lead + i, load8(elf + offset + i)); i += 1 }
        _ = sys(Call.vmUnmap, me, mine.r1, length)
        let theirs = sys(Call.vmMap, d.r1, mem.r1, 0, length, vaddr & ~4095, prot)
        if theirs.status != 0 { return (none, 36) }
        _ = sys(Call.capClose, mem.r1)
    }
    let stack = sys(Call.memCreate, childStackPages, 0)
    if stack.status != 0 { return (none, 37) }
    if sys(Call.vmMap, d.r1, stack.r1, 0, childStackPages * 4096, childStack, Prot.read | Prot.write).status != 0 { return (none, 38) }
    _ = sys(Call.capClose, stack.r1)
    if sys(Call.faultBind, d.r1, faults).status != 0 { return (none, 43) }
    faultCalls = faults
    return (Child(domain: d.r1, entry: entry, me: me, sched: sched), 0)
}

/// Gives the child its startup block (its own Domain, the SchedContext, `extra` as a user0 handle that is already in its table) and starts
/// its thread, with the block's address as the argument. Returns the step that failed, or 0.
func launch(_ child: Child, extra: UInt64 = 0, args: [String] = ["program"], environment: [String] = [], names: [String] = [], mounts: [UInt64] = [], bootfsHandle: UInt64 = 0, logHandle: UInt64 = 0,
            devices: [String] = [], framebuffer: Bool = false, root: Bool = false) -> UInt64 {
    var block = StartupBuilder()
    block.args = args
    block.environment = environment
    block.names = names
    var m: UInt32 = 0
    for h in mounts { block.add(HandleType.nsDir, argument: m, raw: h); m += 1 }
    if bootfsHandle != 0 { block.add(HandleType.bootfs, raw: bootfsHandle) }
    if logHandle != 0 { block.add(HandleType.log, raw: logHandle) }
    let own = sys(Call.capCopy, child.domain, rightKill | rightInspect | rightManage, child.domain)
    if own.status != 0 { return 62 }
    block.add(HandleType.domainSelf, raw: own.r1)
    let schedCopy = sys(Call.capCopy, child.sched, rightCall | rightGrant, child.domain)
    if schedCopy.status != 0 { return 44 }
    block.add(HandleType.schedContext, raw: schedCopy.r1)
    if extra != 0 { block.add(HandleType.user0, raw: extra) }
    if !devices.isEmpty || framebuffer {                                            // after the mounts: their arguments count `names` from 0
        var matches: [DeviceMatch] = []
        for d in devices { guard let m = DeviceMatch.parse(d) else { return 66 }; matches.append(m) }
        guard let bus = busManager, let g = try? bus.grant(matches, framebuffer: framebuffer, to: child.domain, into: &block) else { return 65 }
        handed = g
        grantsMade += 1
    }
    if root {                                                                       // a root lease of its own (devmgr(8)'s, in the end)
        guard let lease = try? RootLease.fromKernel() else { return 67 }
        let trap = sys(Call.lease, 12, lease.handle.raw, 1 << 1)                    // TRAP: the reset, and nothing else of the lease, stays here
        if trap.status == 0 { resetTrap = trap.r1 }
        do throws(Status) { try lease.give(to: child.domain, into: &block) } catch { return 68 }
    }
    guard let at = try? block.install(into: child.domain, from: child.me) else { return 64 }
    let t = sys(Call.threadCreate, child.domain, child.sched, child.entry, childStack + childStackPages * 4096, at, 0)
    if t.status != 0 { return 41 }
    if sys(Call.threadStart, t.r1).status != 0 { return 42 }
    _ = sys(Call.capClose, t.r1)
    return 0
}

/// The words of the kernel's command line (the Memory `line`, 0 without one) for programs, `NAME.WORD=VALUE`, all but the kernel's own (`athanor.`),
/// for the launcher's environment: `croi.log=` gives each program its level, and the rest go to the service of that name.
func programWords(_ line: UInt64, _ me: UInt64) -> [String] {
    guard line != 0 else { return [] }
    let map = sys(Call.vmMap, me, line, 0, 4096, 0, Prot.read)
    guard map.status == 0 else { return [] }
    let kernels: StaticString = "athanor."
    var words: [String] = [], word: [UInt8] = [], at: UInt64 = 0
    while at < 4096 {
        let c = UInt8(truncatingIfNeeded: load8(map.r1 + at))
        at += 1
        if c > 0x20 { word.append(c); continue }                                     // a space, the file's newline or the NUL ends a word
        var same = word.count >= kernels.utf8CodeUnitCount, i = 0
        while same, i < kernels.utf8CodeUnitCount { if unsafe kernels.utf8Start[i] != word[i] { same = false }; i += 1 }
        // A dot, and an equals sign after it.
        var dot = false, whole = false
        for b in word { if b == 0x2E { dot = true } else if b == 0x3D { whole = dot; break } }
        if whole, !same { words.append(String(decoding: word, as: UTF8.self)) }
        word.removeAll()
        if c == 0 { break }
    }
    _ = sys(Call.vmUnmap, me, map.r1, 4096)
    return words
}

/// The number after `word` (which ends in `=`) on the kernel's command line; 0 without it.
func commandLineNumber(_ line: UInt64, _ me: UInt64, _ word: StaticString) -> UInt64 {
    guard line != 0 else { return 0 }
    let map = sys(Call.vmMap, me, line, 0, 4096, 0, Prot.read)
    guard map.status == 0 else { return 0 }
    defer { _ = sys(Call.vmUnmap, me, map.r1, 4096) }
    let n = UInt64(word.utf8CodeUnitCount)
    var at: UInt64 = 0, starts = true
    while at + n < 4096 {
        let c = load8(map.r1 + at)
        if c == 0 { return 0 }
        var i: UInt64 = 0
        while starts, i < n, load8(map.r1 + at + i) == UInt64(unsafe word.utf8Start[Int(i)]) { i += 1 }
        if starts, i == n {
            var value: UInt64 = 0
            at += n
            while at < 4096, value < 1 << 32 {
                let d = load8(map.r1 + at)
                guard d >= 0x30, d <= 0x39 else { break }
                value = value * 10 + d - 0x30
                at += 1
            }
            return value
        }
        starts = c <= 0x20
        at += 1
    }
    return 0
}

nonisolated(unsafe) var exitSet: UInt64 = 0
nonisolated(unsafe) var exitEvents: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
/// The probes' bus manager (the root lease), what the last probe was handed, and the counts the boot line reports.
nonisolated(unsafe) var busManager: BusManager? = nil
nonisolated(unsafe) var handed: DeviceGrant? = nil
nonisolated(unsafe) var grantsMade = 0, grantsCleared = 0, rootHolders = 0

/// Waits until the domain has ended (a Wait_Set watching it), ends what it was handed of the hardware (its lease severed), and returns its
/// exit code. The handle is closed: with it goes the last that names the domain, and its slot.
func exitCode(of domain: UInt64) -> UInt64 {
    let code = waitExit(domain)
    if let g = handed, let bus = busManager { handed = nil; if bus.end(g) { grantsCleared += 1 } }
    _ = sys(Call.capClose, domain)
    return code
}

/// (A fault of a program this started is a call on `faultCalls`, whose thread waits for the answer: the launcher's too, which nobody else hears.)
func waitExit(_ domain: UInt64) -> UInt64 {
    if exitSet == 0 {
        let s = sys(Call.waitsetCreate)
        if s.status != 0 { return 0xdead }
        exitSet = s.r1
        if faultCalls != 0, sys(Call.waitsetWatch, exitSet, faultCalls, 1, faultCalls).status != 0 { return 0xdead }
    }
    if sys(Call.waitsetWatch, exitSet, domain, 1, domain).status != 0 { return 0xdead }
    while true {
        let info = sys(Call.domainInfo, domain)
        if info.status == 0, info.r1 == 2 {
            // Ended by the kernel, not by an exit of its own, before which the launcher has its devices quieted: too late to be sure, but at once.
            if resetTrap != 0, info.r2 >> 48 == 0xfa17 || info.r2 >> 48 == 0xdead { resetMachine() }
            _ = sys(Call.waitsetWatch, exitSet, domain, 0, 0)
            return info.r2
        }
        _ = sys(Call.waitsetWait, exitSet, address(of: &exitEvents), 1, 0)
        while faultCalls != 0 {
            let got = sys(Call.ipcRecv, faultCalls, address(of: &faultWords), 8, 1)
            if got.status != 0 { break }
            // A program's own call, not the kernel's word of a fault: it is dropped, which tells the caller.
            guard got.r3 == 8 | (1 << 63) else { _ = sys(Call.capClose, got.r1); continue }
            // The launcher's fault, which would end devmgr with it and free the memory that the devices are using: no verdict, so that all of it lives
            // until the machine is reset, or, if firmware refuses, for good. (Out of memory, saying more would take some.)
            if resetTrap != 0, faultWords.1 == 7 { log("athanor: userboot: a fault, out of memory\n") } else { sayFault(of: domain) }
            if resetTrap != 0, belongs(faultWords.0, to: domain) { resetMachine(); continue }
            faultWords.0 = 0xfa17_0000_0000_0000 | faultWords.2
            _ = sys(Call.ipcReply, got.r1, address(of: &faultWords), 1, 3)                  // KillDomain, with the code of a fault nobody handles
        }
    }
}

/// The Trap for firmware's reset, kept from the root lease as the launcher was given it; 0 until then.
nonisolated(unsafe) var resetTrap: UInt64 = 0

/// Returns only if firmware refuses.
func resetMachine() {
    log("athanor: userboot: the launcher can't go on: resetting the machine, which stops its devices\n")
    log("athanor: userboot: a GPU's firmware may still be running after the reset: turn the power off before the next system starts\n")
    _ = sys(Call.lease, 13, resetTrap, 1)
    log("athanor: userboot: firmware refused the reset\n")
}

/// Whether `thread`, as a fault names it, is one of `domain`'s.
func belongs(_ thread: UInt64, to domain: UInt64) -> Bool {
    let opened = sys(Call.debug, 1, domain, thread)
    if opened.status == 0 { _ = sys(Call.capClose, opened.r1) }
    return opened.status == 0
}

/// The endpoint the faults of the programs started here are calls on, and the last one's words: thread, kind, address, pc, sp, syndrome.
nonisolated(unsafe) var faultCalls: UInt64 = 0
nonisolated(unsafe) var faultWords: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)

/// Says on the log what faulted, and where it was called from: each return address of its frame records, at most ten, as the program's own ELF
/// file has them (a program started here runs where it was linked).
func sayFault(of domain: UInt64) {
    let kinds: [StaticString] = ["?", "unmapped", "protection", "bus", "illegal", "alignment", "other", "out of memory"]
    var line: [UInt8] = []
    func add(_ s: StaticString) { var i = 0; while i < s.utf8CodeUnitCount { line.append(unsafe s.utf8Start[i]); i += 1 } }
    func add(_ v: UInt64) {
        add("0x")
        var shift = 60, begun = false
        while shift >= 0 {
            let d = UInt8(v >> UInt64(shift) & 15)
            if d != 0 || begun || shift == 0 { line.append(d < 10 ? 0x30 + d : 0x57 + d); begun = true }
            shift -= 4
        }
    }
    // One started earlier and still running (a probe's server) is not `domain`: its thread isn't there, and its name isn't known.
    let thread = sys(Call.debug, 1, domain, faultWords.0)
    add("athanor: userboot: "); if thread.status == 0 { line += startedName } else { add("a program started before") }; add(" faulted: "); add(kinds[faultWords.1 < 8 ? Int(faultWords.1) : 0])
    add(" at "); add(faultWords.2); add(", pc "); add(faultWords.3); add(", syndrome "); add(faultWords.5)
    if thread.status == 0 {
        var saved = [UInt64](repeating: 0, count: 40)
        let got = saved.withUnsafeMutableBufferPointer { b in sys(Call.debug, 4, thread.r1, unsafe UInt64(UInt(bitPattern: b.baseAddress)), 40) }
        #if arch(x86_64)
            var frame = saved[6]                                                        // rbp
        #else
            var frame = saved[29]
        #endif
        var n = 0
        if got.status == 0 { add("; called from") }
        while got.status == 0, n < 10, frame != 0, frame & 7 == 0 {
            var record: [UInt64] = [0, 0]                                               // the caller's frame, and the return address
            let read = record.withUnsafeMutableBufferPointer { b in sys(Call.debug, 6, domain, frame, unsafe UInt64(UInt(bitPattern: b.baseAddress)), 2) }
            guard read.status == 0, read.r1 == 2, record[1] != 0 else { break }
            add(" "); add(record[1])
            guard record[0] > frame else { break }
            frame = record[0]; n += 1
        }
        if n == 0, got.status == 0 { add(" nothing") }
        _ = sys(Call.capClose, thread.r1)
    }
    add("\n")
    line.withUnsafeBufferPointer { b in _ = sys(Call.logWrite, unsafe UInt64(UInt(bitPattern: b.baseAddress)), UInt64(b.count)) }
}
/// The name of the program last started, for `sayFault`.
nonisolated(unsafe) var startedName: [UInt8] = []

// MARK: objects outlive their maker (design 01 section 5) and a doorbell's end is heard (02 section 5)

nonisolated(unsafe) var handoverBuffer: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
nonisolated(unsafe) var heldMemory: UInt64 = 0, heldSignal: UInt64 = 0

/// hello's side of the check (hello/Main.swift): its call brings a Memory and a Signal it made; the reply gives it a doorbell on `bell` (ring bit 0,
/// gone bit 1) whose only other handle is then closed here. The ring is taken; hello is told to end; its end must raise the gone bit.
func lastReference(_ endpoint: UInt64, _ child: UInt64) -> Bool {
    let deadline = UInt64(Clock.monotonic()) + 30_000_000_000
    let got = sys(Call.ipcRecv, endpoint, address(of: &handoverBuffer), 4, deadline)
    guard got.status == 0, got.r3 == 2 | 2 << 32 else { return false }                   // two words, both handles
    heldMemory = handoverBuffer.0; heldSignal = handoverBuffer.1
    let bell = sys(Call.signalCreate)
    guard bell.status == 0 else { return false }
    let door = sys(Call.doorbell, DoorbellOp.create, bell.r1, 1, 2)
    guard door.status == 0 else { return false }
    handoverBuffer.0 = door.r1
    guard sys(Call.ipcReply, got.r1, address(of: &handoverBuffer), 1 | 1 << 8, 0).status == 0 else { return false }
    _ = sys(Call.capClose, door.r1)                                                     // hello holds the only one now
    let rang = sys(Call.signalWait, bell.r1, 1, deadline)
    guard rang.status == 0, rang.r1 == 1 else { return false }
    guard sys(Call.signalRaise, heldSignal, 1).status == 0 else { return false }       // hello may end
    let gone = sys(Call.signalWait, bell.r1, 2, deadline)                               // woken by the end of hello's domain
    _ = sys(Call.capClose, bell.r1)
    return gone.status == 0 && gone.r1 == 2
}

/// After hello's domain was reaped: the Memory still holds hello's mark and the Signal still takes raises; closing them ends them.
func outlived(_ me: UInt64) -> Bool {
    let at = sys(Call.vmMap, me, heldMemory, 0, 4096, 0, Prot.read)
    guard at.status == 0, load64(at.r1) == 0x1a57_4ef0_0000_0007 else { return false }
    _ = sys(Call.vmUnmap, me, at.r1, 4096)
    guard sys(Call.signalRaise, heldSignal, 4).status == 0, sys(Call.signalWait, heldSignal, 4, 1).r1 == 4 else { return false }
    return sys(Call.capClose, heldMemory).status == 0 && sys(Call.capClose, heldSignal).status == 0
}

/// Starts the launcher, and returns when it has ended well.
func system(_ domain: UInt64, _ bootfs: UInt64, _ systemLog: UInt64, sched: UInt64, faults: UInt64, commandLine: UInt64) {
    // The desktop runs under the launcher: manifests in bootfs name each service and what it is given (system/launch). It has no hardware
    // authority: it gets a root lease made here, which it gives to devmgr(8) and has no longer.
    let (lnChild, whyLn) = spawn("athanor/launcher", me: domain, sched: sched, faults: faults, authority: 3)
    if whyLn != 0 { die(whyLn + 350, domain) }
    let lnBoot = sys(Call.capCopy, bootfs, (1 << 8) | rightGrant, lnChild.domain)
    let lnLog = sys(Call.capCopy, systemLog, (1 << 8) | rightGrant, lnChild.domain)
    if lnBoot.status != 0 || lnLog.status != 0 { die(0x9330, domain) }
    if launch(lnChild, args: ["launcher"], environment: programWords(commandLine, domain), bootfsHandle: lnBoot.r1, logHandle: lnLog.r1, root: true) != 0 { die(0x9331, domain) }
    let lnExit = exitCode(of: lnChild.domain)
    if lnExit != 0 { die(0xb000 + lnExit, domain) }
}

// MARK: entry

@_cdecl("user_main")
public func userMain(_ domain: UInt64, _ bootfs: UInt64, _ systemLog: UInt64, _ commandLine: UInt64) {
    log("athanor: userboot runs in its own domain, loaded from bootfs\n")
    if load64(supportPage) != 1 { die(20, domain) }                              // the ABI version
    if load64(supportPage + 16) == 0 { die(21, domain) }                         // the counter's rate
    let ep = sys(Call.endpointCreate)
    if ep.status != 0 { die(1, domain) }
    if sys(Call.faultBind, domain, ep.r1).status != 0 { die(2, domain) }
    let sched = sys(Call.schedCreate, 1, 5, 2, 0, 0)
    if sched.status != 0 { die(3, domain) }
    // Stage 1: a thread of this domain, on a stack made with mem_create and vm_map.
    let mem = sys(Call.memCreate, 1, 0)
    if mem.status != 0 { die(30, domain) }
    let map = sys(Call.vmMap, domain, mem.r1, 0, 4096, 0, 3)
    if map.status != 0 { die(31, domain) }
    let entry = UInt64(unsafe unsafeBitCast(childMain as @convention(c) (UInt64) -> Void, to: UInt.self))
    let thread = sys(Call.threadCreate, domain, sched.r1, entry, map.r1 + 4096, ep.r1, address(of: &threadCell))
    if thread.status != 0 { die(4, domain) }
    if sys(Call.threadStart, thread.r1).status != 0 { die(5, domain) }
    let buffer = address(of: &ipcBuffer)
    let fault = sys(Call.ipcRecv, ep.r1, buffer, 8)                              // its fault, as a call
    if fault.status != 0 { die(6, domain) }
    if fault.r3 != 8 | (1 << 63) { die(7, domain) }                              // 8 words, from the kernel
    if ipcBuffer.1 != 1 { die(8, domain) }                                       // kind: unmapped
    if ipcBuffer.2 != faultAddress { die(9, domain) }
    ipcBuffer.0 = UInt64(unsafe unsafeBitCast(recoverMain as @convention(c) () -> Void, to: UInt.self))
    if sys(Call.ipcReply, fault.r1, buffer, 1, 1).status != 0 { die(10, domain) }          // ResumeAt
    let call = sys(Call.ipcRecv, ep.r1, buffer, 8)                               // the thread's own call
    if call.status != 0 { die(11, domain) }
    if call.r3 != 0 { die(12, domain) }
    if call.r2 != 0x55 { die(13, domain) }                                       // its thread pointer was right
    _ = sys(Call.ipcReply, call.r1, buffer, 0, 0)
    log("athanor: userboot: a fault became a call and its thread resumed at the recovery address\n")
    // Stage 2: programs from bootfs.
    let size = sys(Call.capInfo, bootfs)                                         // (the kernel passed a Memory handle)
    if size.status != 0 { die(50, domain) }
    bootSize = 1 << 20                                                           // the image's size is its directory's end; mapped generously
    let image = sys(Call.vmMap, domain, bootfs, 0, 4096, 0, Prot.read)
    if image.status != 0 { die(51, domain) }
    bootBase = image.r1
    let dirSize = 16 + load32(bootBase + 4)
    let pagesNeeded = (dirSize + 4095) >> 12
    if pagesNeeded > 1 { _ = sys(Call.vmUnmap, domain, bootBase, 4096); bootBase = sys(Call.vmMap, domain, bootfs, 0, pagesNeeded << 12, 0, Prot.read).r1 }
    // Map the whole image: its size is the last file's end; ask the directory.
    var end: UInt64 = dirSize
    var at: UInt64 = 16
    while at + 12 <= dirSize {
        let nameLength = load32(bootBase + at), dataLength = load32(bootBase + at + 4), dataOffset = load32(bootBase + at + 8)
        if dataOffset + dataLength > end { end = dataOffset + dataLength }
        at += (12 + nameLength + 3) & ~3
    }
    _ = sys(Call.vmUnmap, domain, bootBase, pagesNeeded << 12)
    let whole = sys(Call.vmMap, domain, bootfs, 0, ((end + 4095) >> 12) << 12, 0, Prot.read)
    if whole.status != 0 { die(52, domain) }
    bootBase = whole.r1; bootSize = end
    // An image for a person holds no probes (kernel/run.cmake): the system alone.
    if bootfsFind("athanor/hello") == nil {
        system(domain, bootfs, systemLog, sched: sched.r1, faults: ep.r1, commandLine: commandLine)
        die(Step.ok, domain)
    }
    let (hello, why) = spawn("athanor/hello", me: domain, sched: sched.r1, faults: ep.r1)
    if why != 0 { die(why, domain) }
    let handover = sys(Call.endpointCreate)                                       // hello sends what it made here
    if handover.status != 0 { die(65, domain) }
    let helloCalls = sys(Call.capCopy, handover.r1, rightCall | rightGrant, hello.domain)
    if helloCalls.status != 0 { die(66, domain) }
    let served = launch(hello, extra: helloCalls.r1)
    if served != 0 { die(served, domain) }
    let heard = lastReference(handover.r1, hello.domain)
    if exitCode(of: hello.domain) != 7 { die(64, domain) }
    log("athanor: userboot: hello ran in a domain of its own and ended with 7\n")
    if !heard || !outlived(domain) { die(67, domain) }
    _ = sys(Call.capClose, handover.r1)
    log("athanor: userboot: a Memory and a Signal hello made outlived it, and its doorbell's last handle woke the bell with its gone bit\n")
    let (crash, why2) = spawn("athanor/crash", me: domain, sched: sched.r1, faults: ep.r1)
    if why2 != 0 { die(why2 + 20, domain) }
    let served1 = launch(crash)
    if served1 != 0 { die(served1 + 10, domain) }
    let cf = sys(Call.ipcRecv, ep.r1, buffer, 8)
    if cf.status != 0 { die(71, domain) }
    if cf.r3 != 8 | (1 << 63) || ipcBuffer.2 != faultAddress { die(72, domain) }
    ipcBuffer.0 = 0x42
    if sys(Call.ipcReply, cf.r1, buffer, 1, 3).status != 0 { die(73, domain) }              // KillDomain
    if exitCode(of: crash.domain) != 0x42 { die(74, domain) }
    log("athanor: userboot: crash faulted and its domain was killed by its fault endpoint\n")
    let (floorChild, why3) = spawn("athanor/floor", me: domain, sched: sched.r1, faults: ep.r1)
    if why3 != 0 { die(why3 + 40, domain) }
    let served2 = launch(floorChild)
    if served2 != 0 { die(served2 + 20, domain) }
    if exitCode(of: floorChild.domain) != 0 { die(90, domain) }
    log("athanor: userboot: floor ran and ended with 0\n")
    // The Node slice: a status server on an endpoint of ours, and a client that attaches with its own Memory.
    let service = sys(Call.endpointCreate)
    if service.status != 0 { die(100, domain) }
    let (server, why4) = spawn("athanor/status", me: domain, sched: sched.r1, faults: ep.r1)
    if why4 != 0 { die(why4 + 50, domain) }
    let serverHandle = sys(Call.capCopy, service.r1, rightReply | rightManage, server.domain)
    if serverHandle.status != 0 { die(101, domain) }
    let served3 = launch(server, extra: serverHandle.r1)
    if served3 != 0 { die(served3 + 30, domain) }
    let (client, why5) = spawn("athanor/nodecat", me: domain, sched: sched.r1, faults: ep.r1)
    if why5 != 0 { die(why5 + 60, domain) }
    let clientHandle = sys(Call.capCopy, service.r1, rightCall, client.domain)
    if clientHandle.status != 0 { die(102, domain) }
    let served4 = launch(client, extra: clientHandle.r1)
    if served4 != 0 { die(served4 + 40, domain) }
    if exitCode(of: client.domain) != 0 { die(103, domain) }
    // the client's reaping closed its badge: the server was told, before this call, that session 1 ended
    let probe = sys(Call.badgeMint, service.r1, 99)
    if probe.status != 0 { die(105, domain) }
    let q = sys(Call.ipcCall, probe.r1, address(of: &ipcBuffer), 0, 4, 1)
    if q.status != 0 || ipcBuffer.0 != 1 { die(106, domain) }
    _ = sys(Call.capClose, probe.r1)
    _ = sys(Call.domainKill, server.domain, 0x55)
    if exitCode(of: server.domain) != 0x55 { die(104, domain) }
    log("athanor: userboot: a Node client attached to the status server and read through its session memory\n")
    // The IPC runtime: the generated Echo server in one domain, its generated client in another.
    let echo = sys(Call.endpointCreate)
    if echo.status != 0 { die(110, domain) }
    let (echod, why6) = spawn("athanor/echod", me: domain, sched: sched.r1, faults: ep.r1)
    if why6 != 0 { die(why6 + 70, domain) }
    let echoServer = sys(Call.capCopy, echo.r1, rightReply | rightManage, echod.domain)
    if echoServer.status != 0 { die(111, domain) }
    let served5 = launch(echod, extra: echoServer.r1)
    if served5 != 0 { die(served5 + 80, domain) }
    let (echocall, why7) = spawn("athanor/echocall", me: domain, sched: sched.r1, faults: ep.r1)
    if why7 != 0 { die(why7 + 90, domain) }
    let echoClient = sys(Call.capCopy, echo.r1, rightCall, echocall.domain)
    if echoClient.status != 0 { die(112, domain) }
    let served6 = launch(echocall, extra: echoClient.r1)
    if served6 != 0 { die(served6 + 100, domain) }
    let echoExit = exitCode(of: echocall.domain)
    if echoExit != 0 { die(0x1000 + echoExit, domain) }
    let (echocount, why8) = spawn("athanor/echocount", me: domain, sched: sched.r1, faults: ep.r1)
    if why8 != 0 { die(why8 + 110, domain) }
    let countClient = sys(Call.capCopy, echo.r1, rightCall, echocount.domain)
    if countClient.status != 0 { die(115, domain) }
    let served7 = launch(echocount, extra: countClient.r1)
    if served7 != 0 { die(served7 + 120, domain) }
    let countExit = exitCode(of: echocount.domain)
    if countExit != 0 { die(0x2000 + countExit, domain) }
    _ = sys(Call.domainKill, echod.domain, 0x56)
    if exitCode(of: echod.domain) != 0x56 { die(114, domain) }
    log("athanor: userboot: generated IPC clients and servers talked across two domains\n")
    // The Node protocol over a served tree, from another domain.
    let tree = sys(Call.endpointCreate)
    if tree.status != 0 { die(130, domain) }
    let (nodesrv, why9) = spawn("athanor/nodesrv", me: domain, sched: sched.r1, faults: ep.r1)
    if why9 != 0 { die(why9 + 130, domain) }
    let treeServer = sys(Call.capCopy, tree.r1, rightReply | rightManage, nodesrv.domain)
    if treeServer.status != 0 { die(131, domain) }
    let served8 = launch(nodesrv, extra: treeServer.r1)
    if served8 != 0 { die(served8 + 140, domain) }
    let (nodeget, why10) = spawn("athanor/nodeget", me: domain, sched: sched.r1, faults: ep.r1)
    if why10 != 0 { die(why10 + 150, domain) }
    let treeClient = sys(Call.capCopy, tree.r1, rightCall | rightGrant, nodeget.domain)
    if treeClient.status != 0 { die(132, domain) }
    let served9 = launch(nodeget, extra: treeClient.r1)
    if served9 != 0 { die(served9 + 160, domain) }
    let getExit = exitCode(of: nodeget.domain)
    if getExit != 0 { die(0x3000 + getExit, domain) }
    _ = sys(Call.domainKill, nodesrv.domain, 0x57)
    if exitCode(of: nodesrv.domain) != 0x57 { die(133, domain) }
    log("athanor: userboot: a Node client walked and read a served tree, and used a node capability\n")
    // Hardware: a program holding the HARDWARE authority finds a PCI device through leased windows. The probes after it are drivers, handed
    // their devices by this program, the bus manager until the launcher.
    Process.use(own: domain, sched: sched.r1)                                     // the PCI library maps through this domain
    if let root = try? RootLease.fromKernel() { busManager = BusManager(root: root) } else { die(0x9600, domain) }
    let (fbChild, whyF) = spawn("athanor/fbprobe", me: domain, sched: sched.r1, faults: ep.r1)
    if whyF != 0 { die(whyF + 270, domain) }
    let fbStart = launch(fbChild, framebuffer: true)
    if fbStart != 0 { die(fbStart + 280, domain) }
    let fbExit = exitCode(of: fbChild.domain)
    if fbExit != 0 { die(0x8000 + fbExit, domain) }
    // The log on the screen, from here to the launcher. It is no probe: its grant is counted with none of them.
    let (slChild, whySl) = spawn("athanor/screenlog", me: domain, sched: sched.r1, faults: ep.r1)
    if whySl != 0 { die(0x9340 + whySl, domain) }
    let slLog = sys(Call.capCopy, systemLog, (1 << 8) | rightGrant, slChild.domain)
    if slLog.status != 0 || launch(slChild, logHandle: slLog.r1, framebuffer: true) != 0 { die(0x9341, domain) }
    let screenGrant = handed
    handed = nil
    grantsMade -= 1
    let (hwChild, whyH) = spawn("athanor/hwprobe", me: domain, sched: sched.r1, faults: ep.r1, authority: 5)
    if whyH != 0 { die(whyH + 210, domain) }
    let probeStart = launch(hwChild)
    if probeStart != 0 { die(probeStart + 220, domain) }
    let probeExit = exitCode(of: hwChild.domain)
    if probeExit != 0 { die(0x5000 + probeExit, domain) }
    let (confChild, whyC) = spawn("athanor/conformance", me: domain, sched: sched.r1, faults: ep.r1, authority: 1)
    if whyC != 0 { die(whyC + 330, domain) }
    let confStart = launch(confChild)
    if confStart != 0 { die(confStart + 340, domain) }
    let confExit = exitCode(of: confChild.domain)
    if confExit != 0 { die(0x9000 + confExit, domain) }
    // Threads at once (smpstress(8)): IPC, signals, address waits, a lock, a child domain killed while it runs, memory taken from under its threads.
    // It loads its child from bootfs, so it holds MINT_EXEC and the image.
    let (smpChild, whyM) = spawn("athanor/smpstress", me: domain, sched: sched.r1, faults: ep.r1, authority: 3)
    if whyM != 0 { die(0x9410 + whyM, domain) }
    let smpBoot = sys(Call.capCopy, bootfs, 1 << 8, smpChild.domain)
    if smpBoot.status != 0 { die(0x9401, domain) }
    if launch(smpChild, args: ["smpstress"], bootfsHandle: smpBoot.r1) != 0 { die(0x9402, domain) }
    let smpExit = exitCode(of: smpChild.domain)
    if smpExit != 0 { die(0xc0000 + smpExit, domain) }
    let (dtChild, whyD) = spawn("athanor/dispatchtest", me: domain, sched: sched.r1, faults: ep.r1)
    if whyD != 0 { die(whyD + 290, domain) }
    let dtStart = launch(dtChild)
    if dtStart != 0 { die(dtStart + 300, domain) }
    let dtExit = exitCode(of: dtChild.domain)
    if dtExit != 0 { die(0xa000 + dtExit, domain) }
    let (ipChild, whyI) = spawn("athanor/inputprobe", me: domain, sched: sched.r1, faults: ep.r1)
    if whyI != 0 { die(whyI + 310, domain) }
    let ipStart = launch(ipChild, devices: ["1af4:1052", "1af4:1012"])
    if ipStart != 0 { die(ipStart + 320, domain) }
    let ipExit = exitCode(of: ipChild.domain)
    if ipExit != 0 { die(0xb000 + ipExit, domain) }
    if grantsCleared != grantsMade { die(0x9601, domain) }
    var said = "athanor: userboot: hardware: " + String(grantsMade)
    said += " probes handed their devices alone, each grant severed at its end; "
    said += String(rootHolders) + " probe held the root lease (hwprobe)\n"
    Log.write(said)
    // Paged and resizable memory: userboot is the pager of a Paged memory; its child reads two pages and the pager hears of each once.
    let mapRW: UInt64 = (1 << 8) | (1 << 9)
    let pg = sys(Call.endpointCreate)
    let paged = sys(Call.memCreate, 4, 8, 0, pg.r1)
    let staging = sys(Call.memCreate, 1, 1)
    let stagingAt = sys(Call.vmMap, domain, staging.r1, 0, 4096, 0, Prot.read | Prot.write)
    if pg.status != 0 || paged.status != 0 || staging.status != 0 || stagingAt.status != 0 { die(0x9001, domain) }
    let (pagedChild, whyP) = spawn("athanor/pageuser", me: domain, sched: sched.r1, faults: ep.r1)
    if whyP != 0 { die(whyP + 290, domain) }
    let given = sys(Call.capCopy, paged.r1, mapRW | rightGrant, pagedChild.domain)
    if given.status != 0 { die(0x9002, domain) }
    let startedP = launch(pagedChild, extra: given.r1, args: ["pageuser", "paged"])
    if startedP != 0 { die(startedP + 300, domain) }
    var asked: UInt64 = 0
    while asked < 2 {
        let req = sys(Call.ipcRecv, pg.r1, buffer, 8)
        if req.status != 0 || req.r2 != 2 || req.r3 != 4 | (1 << 63) { die(0x9003, domain) }
        let page = ipcBuffer.1
        if page != 1 && page != 3 { die(0x9004, domain) }
        store8(stagingAt.r1, 0x40 + page)
        let supplied = sys(Call.mem, 1, paged.r1, page, staging.r1, 0, 1)
        if supplied.status != 0 || supplied.r1 != 1 { die(0x9005, domain) }
        if sys(Call.ipcReply, req.r1, buffer, 0, 0).status != 0 { die(0x9006, domain) }
        asked += 1
    }
    if exitCode(of: pagedChild.domain) != 0 { die(0x9007, domain) }
    for mode in ["resize", "self"] {
        let (c, why) = spawn("athanor/pageuser", me: domain, sched: sched.r1, faults: ep.r1)
        if why != 0 { die(why + 310, domain) }
        let st = launch(c, args: ["pageuser", mode])
        if st != 0 { die(st + 320, domain) }
        let f = sys(Call.ipcRecv, ep.r1, buffer, 8)
        if f.status != 0 || f.r3 != 8 | (1 << 63) || ipcBuffer.1 != 3 { die(0x9008, domain) }          // a bus error
        ipcBuffer.0 = 0x42
        if sys(Call.ipcReply, f.r1, buffer, 1, 3).status != 0 { die(0x9009, domain) }
        if exitCode(of: c.domain) != 0x42 { die(0x900a, domain) }
    }
    log("athanor: userboot: paged memory, resize and self-paging checked\n")
    // Debugging: stop a spinning thread of another domain, read and write its memory and registers, resume it.
    let shared = sys(Call.memCreate, 1, 1)
    let sharedHere = sys(Call.vmMap, domain, shared.r1, 0, 4096, 0, Prot.read | Prot.write)
    if shared.status != 0 || sharedHere.status != 0 { die(0x9101, domain) }
    let (spinner, whyS) = spawn("athanor/pageuser", me: domain, sched: sched.r1, faults: ep.r1)
    if whyS != 0 { die(whyS + 330, domain) }
    let sharedThere = sys(Call.capCopy, shared.r1, mapRW | rightGrant, spinner.domain)
    if sharedThere.status != 0 { die(0x9102, domain) }
    if launch(spinner, extra: sharedThere.r1, args: ["pageuser", "spin"]) != 0 { die(0x9103, domain) }
    var spins: UInt64 = 0
    while mmioRead64(sharedHere.r1 + 8) == 0 || mmioRead64(sharedHere.r1) == 0 { pause(); spins += 1; if spins > 400_000_000 { logHex(mmioRead64(sharedHere.r1)); logHex(mmioRead64(sharedHere.r1 + 8)); die(0x9104, domain) } }       // it runs
    let spinAt = mmioRead64(sharedHere.r1 + 8)
    let listed = sys(Call.debug, 0, spinner.domain, 0, buffer, 4)
    if listed.status != 0 || listed.r1 != 1 { die(0x9105, domain) }
    let opened = sys(Call.debug, 1, spinner.domain, ipcBuffer.0)
    if opened.status != 0 { die(0x9106, domain) }
    let stopped = sys(Call.debug, 2, opened.r1)
    if stopped.status != 0 || stopped.r1 != 1 { die(0x9107, domain) }
    while sys(Call.debug, 4, opened.r1, buffer, 4).status != 0 { pause(); spins += 1; if spins > 4_000_000_000 { die(0x9108, domain) } }            // not running any more
    let seen = sys(Call.debug, 6, spinner.domain, spinAt, buffer, 1)
    if seen.status != 0 || seen.r1 != 1 || ipcBuffer.0 != mmioRead64(sharedHere.r1) { die(0x9109, domain) }                                    // what it counted, and no more
    ipcBuffer.0 = 1 << 40
    if sys(Call.debug, 7, spinner.domain, spinAt, buffer, 1).status != 0 || mmioRead64(sharedHere.r1) != 1 << 40 { die(0x910a, domain) }       // a write into a stopped domain
    if sys(Call.debug, 3, opened.r1).r1 != 0 { die(0x910b, domain) }
    while mmioRead64(sharedHere.r1) == 1 << 40 { pause(); spins += 1; if spins > 4_000_000_000 { die(0x910c, domain) } }                                 // it counts on from there
    log("athanor: userboot: debug stopped a thread, read and wrote its memory, and resumed it\n")
    _ = sys(Call.domainKill, spinner.domain, 0x55)
    if exitCode(of: spinner.domain) != 0x55 { die(0x910d, domain) }
    // On a board whose owner is watching, long enough to read; no test needs it.
    let hold = commandLineNumber(commandLine, domain, "athanor.loghold=")
    if hold > 0 { sleep(until: Clock.monotonic() + Int64(min(hold, 60)) * 1_000_000_000) }
    _ = sys(Call.domainKill, slChild.domain, 0x58)
    let slExit = waitExit(slChild.domain)
    if slExit != 0x58, slExit != 0 { die(0x9342, domain) }                         // 0: there was no framebuffer
    if let g = screenGrant, let bus = busManager, !bus.end(g) { die(0x9343, domain) }
    _ = sys(Call.capClose, slChild.domain)
    if slExit == 0x58 { log("athanor: userboot: the log was on the screen while the probes ran\n") }
    system(domain, bootfs, systemLog, sched: sched.r1, faults: ep.r1, commandLine: commandLine)
    let (gfx, whyG) = spawn("athanor/gfxprobe", me: domain, sched: sched.r1, faults: ep.r1)
    if whyG != 0 { die(whyG + 340, domain) }
    if launch(gfx, framebuffer: true) != 0 { die(0x9201, domain) }
    let gfxExit = exitCode(of: gfx.domain)
    if gfxExit != 0 { die(0x9200 + gfxExit, domain) }
    die(Step.ok, domain)
}

@_cdecl("child_main")
func childMain(_ endpoint: UInt64) {
    childEndpoint = endpoint
    childTag = ath_thread_word() == threadWord ? 0x55 : 0x66
    ath_touch(faultAddress)                                                          // faults; answered with ResumeAt recoverMain
    _ = sys(Call.threadExit, 99)
}

@_cdecl("recover_main")
func recoverMain() {
    _ = sys(Call.ipcCall, childEndpoint, address(of: &ipcBuffer), 0, childTag, 0)             // a buffer even for no words
    _ = sys(Call.threadExit, 0)
    while true {}
}

/// The value as 16 hex digits and a newline on the console, for the checks that stop with a number to explain.
func logHex(_ v: UInt64) {
    let digits: StaticString = "0123456789abcdef"
    var i: UInt64 = 0
    while i < 16 { _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe digits.utf8Start)) + ((v >> ((15 - i) * 4)) & 15), 1); i += 1 }
    log("\n")
}

/// Gives the core to whoever else waits for it: a wait on a word that cannot change, whose deadline is long past.
func pause() {
    let word = address(of: &pauseWord)
    _ = sys(Call.addrWait, word, 0, 1, 0)
}
nonisolated(unsafe) var pauseWord: UInt64 = 0
