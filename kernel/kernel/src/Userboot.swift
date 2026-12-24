// [BM] The first user program, loaded from bootfs (slice 10a): the kernel makes a domain for `athanor/userboot`, maps the ELF's loadable
// segments from fresh Memory objects (the bytes copied in; text readable and executable, data readable and writable), a stack,
// gives the domain a Domain handle (x0) and the LOG authority, and starts one thread. What it prints is its own; its domain ends
// when it calls `domain_kill` on itself, and the kernel then checks that nothing leaked. The bootfs directory is read here with
// plain byte loads (lib/loader's reader works on spans for the ProgramLoader); one more reader is a thin copy, to go when userboot
// is itself the loader of everything else.
import KernelC

private func rd8(_ a: UInt64) -> UInt64 { (Crucible.readWord(a & ~7) >> ((a & 7) * 8)) & 0xff }
private func rd32(_ a: UInt64) -> UInt64 { rd8(a) | rd8(a + 1) << 8 | rd8(a + 2) << 16 | rd8(a + 3) << 24 }
private func rd64(_ a: UInt64) -> UInt64 { rd32(a) | rd32(a + 4) << 32 }

/// The file `name` in the bootfs image at `base` (`size` bytes): its offset and length.
private func bootfsFind(_ base: UInt64, _ size: UInt64, _ name: StaticString) -> (offset: UInt64, length: UInt64)? {
    guard size >= 16, rd32(base) == 0xA56D_3FF9 else { return nil }
    let end = 16 + rd32(base + 4)
    guard end <= size else { return nil }
    var at: UInt64 = 16
    while at + 12 <= end {
        let nameLength = rd32(base + at), dataLength = rd32(base + at + 4), dataOffset = rd32(base + at + 8)
        guard nameLength >= 1, at + 12 + nameLength <= end else { return nil }
        if Int(nameLength) - 1 == name.utf8CodeUnitCount {
            var same = true, i = 0
            while i < name.utf8CodeUnitCount { if rd8(base + at + 12 + UInt64(i)) != UInt64(unsafe name.utf8Start[i]) { same = false; break }; i += 1 }
            if same { return dataOffset + dataLength <= size ? (dataOffset, dataLength) : nil }
        }
        at += (12 + nameLength + 3) & ~3
    }
    return nil
}

/// The cores userboot's threads may run on: every core online, or the first N with `athanor.cores=N` on the command line (at least one).
func userbootCores() -> UInt64 {
    var n = coresOnline
    if let want = commandLineNumber("athanor.cores="), want >= 1, want < n { n = want }
    return n
}

/// Userboot's domain while it runs (0 otherwise): a core that goes idle after it ends kicks the boot core, which waits for that.
nonisolated(unsafe) var userbootDomain: UInt64 = 0
func userbootEnded() -> Bool { userbootDomain != 0 && (Domain.state(userbootDomain) >= 2 || Domain.liveThreads(userbootDomain) == 0) }

/// Starts userboot, the first program, from the bootfs, and runs the system until userboot ends.
func runUserboot() {
    guard hasLoader(), let h = HandoffSummary.read(), h.hasBootfs else { return }
    let free0 = FrameTable.freeFrames
    func fail(_ why: StaticString) { console { putsRaw("athanor: userboot: failed: "); putsRaw(why); putsRaw("\n") } }
    guard let file = bootfsFind(h.bootfs, h.bootfsSize, "athanor/userboot") else { fail("not in bootfs"); return }
    let elf = h.bootfs + file.offset
    guard rd32(elf) == 0x464c_457f, rd8(elf + 4) == 2, rd8(elf + 5) == 1, rd64(elf + 0x20) != 0 else { fail("not an ELF"); return }   // 64-bit, little-endian
    let entry = rd64(elf + 0x18), phoff = rd64(elf + 0x20), phnum = rd8(elf + 0x38) | rd8(elf + 0x39) << 8
    let cores = userbootCores()                                                                  // the cores the threads run on
    guard Scheduler.boot(cores: Int(cores)) else { fail("scheduler"); return }
    guard Kernel.boot() else { fail("arenas"); return }
    reportArenas()
    guard let dom = Domain.create(), let dobj = Arena.allocate(Kernel.arena(.domain), data: dom) else { fail("domain"); return }
    CapTable.setCounting(Domain.capTable(dom), true)                                              // its handles end their objects at the last one
    Domain.setIdentity(dom, index: dobj.index, parent: 0)
    _ = Arena.retain(Kernel.arena(.domain), dobj.index, generation: dobj.generation)             // the kernel's own handle: it reads the record after the domain's end
    Domain.setAuthority(dom, Domain.authorityLog | Domain.authorityMintExec | Domain.authorityHardware)
    var segments: UInt64 = 0, p: UInt64 = 0
    while p < phnum {
        let ph = elf + phoff + p * 56
        p += 1
        guard rd32(ph) == 1 else { continue }                                                  // PT_LOAD
        let flags = rd32(ph + 4), offset = rd64(ph + 8), vaddr = rd64(ph + 16), filesz = rd64(ph + 32), memsz = rd64(ph + 40)
        guard offset + filesz <= file.length, filesz <= memsz, vaddr >= Domain.firstMappable else { fail("bad segment"); return }
        let lead = vaddr & 4095, pages = (lead + memsz + 4095) >> 12
        let access = Access(bits: UInt8((flags & 4 != 0 ? 1 : 0) | (flags & 2 != 0 ? 2 : 0) | (flags & 1 != 0 ? 4 : 0)))
        guard let obj = MemoryObject.create(Kernel.arena(.memory), pages: pages, eager: true, owner: dobj.index + 1) else { fail("segment memory"); return }
        let header = MemoryObject.header(Arena.data(Kernel.arena(.memory), obj.index))
        var i: UInt64 = 0
        while i < filesz {                                                                      // the bytes in, one at a time through the page frames
            let to = lead + i
            let frame = UInt64(CorePages.lookup(header, to >> 12)) << 12
            let word = frame + (to & 4095 & ~7)
            let shift = (to & 7) * 8
            Crucible.writeWord(word, (Crucible.readWord(word) & ~(0xff << shift)) | rd8(elf + offset + i) << shift)
            i += 1
        }
        let (st, _) = Domain.map(dom, header: header, objectPages: pages, offset: 0, pages: pages, hint: vaddr & ~4095, access: access, ceiling: access, eager: true)
        guard st == .ok else { fail("segment map"); return }
        segments += 1
    }
    // Four pages of stack, below the first segment, and the domain's handle to itself.
    guard let stk = MemoryObject.create(Kernel.arena(.memory), pages: 4, eager: false, owner: dobj.index + 1) else { fail("stack"); return }
    let sh = MemoryObject.header(Arena.data(Kernel.arena(.memory), stk.index)), rw = Access(bits: 3)
    let stackBase: UInt64 = Crucible.userBase + 0x4000_0000                                    // userBase + 1 GiB
    guard Domain.map(dom, header: sh, objectPages: 4, offset: 0, pages: 4, hint: stackBase, access: rw, ceiling: rw, eager: false).0 == .ok else { fail("stack map"); return }
    guard let sched = SchedContext.create(kind: .timeshare, priority: 5, quantum: 2, budget: 0, period: 0),
          let dhandle = CapTable.install(Domain.capTable(dom), kind: .domain, index: dobj.index, objectGeneration: dobj.generation,
                                         rights: Rights(bits: Rights.manage.bits | Syscall.killRight.bits | Rights.inspect.bits)),
          let t = Thread.create(domain: dom, sched: sched, entry: entry, sp: stackBase + 4 * 4096, arg: dhandle.raw, core: 0),
          let tobj = Arena.allocate(Kernel.arena(.thread), data: t, owner: dobj.index + 1) else { fail("thread"); return }
    Thread.setSelf(t, index: tobj.index, generation: tobj.generation)
    // The bootfs image as a Memory the program can map (a copy: the kernel's own frames are not Memory objects), in its second argument.
    guard let bootMem = MemoryObject.create(Kernel.arena(.memory), pages: (h.bootfsSize + 4095) >> 12, eager: true, owner: dobj.index + 1) else { fail("bootfs memory"); return }
    let bh = MemoryObject.header(Arena.data(Kernel.arena(.memory), bootMem.index))
    var off: UInt64 = 0
    while off < h.bootfsSize {
        let frame = UInt64(CorePages.lookup(bh, off >> 12)) << 12
        var w: UInt64 = 0
        while w < 4096, off + w < h.bootfsSize { Crucible.writeWord(frame + w, Crucible.readWord(h.bootfs + off + w)); w += 8 }
        off += 4096
    }
    guard let bootHandle = CapTable.install(Domain.capTable(dom), kind: .memory, index: bootMem.index, objectGeneration: bootMem.generation,
                                            rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits | Rights.mapRead.bits)) else { fail("bootfs handle"); return }
    Crucible.setSecondArgument(Thread.registers(t), bootHandle.raw)
    // The system log, as a Memory it may map read only (and give on), in its third argument: the ring moves into the Memory's frames.
    if logOn, let logMem = MemoryObject.create(Kernel.arena(.memory), pages: Log.pages, eager: true, owner: 0) {
        let lh = MemoryObject.header(Arena.data(Kernel.arena(.memory), logMem.index))
        var frames = InlineArray<9, UInt64>(repeating: 0)
        var p: UInt64 = 0
        while p < Log.pages { frames[Int(p)] = UInt64(CorePages.lookup(lh, p)) << 12; p += 1 }
        guard let logHandle = CapTable.install(Domain.capTable(dom), kind: .memory, index: logMem.index, objectGeneration: logMem.generation,
                                               rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits | Rights.mapRead.bits)) else { fail("log handle"); return }
        _ = Arena.retain(Kernel.arena(.memory), logMem.index, generation: logMem.generation)         // the kernel's own reference: it writes here until `unshare`
        Log.holding = (logMem.index, logMem.generation)
        Log.share(frames)
        Crucible.setThirdArgument(Thread.registers(t), logHandle.raw)
    }
    // The kernel's command line, NUL-terminated in a page it may map read only, in its fourth: the words for programs (`croi.log=`) are there.
    if h.cmdline != 0, h.cmdlineLength < 4096, let line = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: true, owner: dobj.index + 1) {
        let frame = UInt64(CorePages.lookup(MemoryObject.header(Arena.data(Kernel.arena(.memory), line.index)), 0)) << 12
        var i: UInt64 = 0, word: UInt64 = 0                                                     // the frame is zeroed: the NUL is there
        while i < h.cmdlineLength {
            word |= UInt64(HandoffSummary.byte(h.cmdline + i)) << ((i & 7) * 8)
            i += 1
            if i & 7 == 0 || i == h.cmdlineLength { Crucible.writeWord(frame + ((i - 1) & ~7), word); word = 0 }
        }
        guard let lineHandle = CapTable.install(Domain.capTable(dom), kind: .memory, index: line.index, objectGeneration: line.generation,
                                                rights: Rights(bits: Rights.inspect.bits | Rights.mapRead.bits)) else { fail("command line handle"); return }
        Crucible.setFourthArgument(Thread.registers(t), lineHandle.raw)
    }
    Domain.threadAdded(dom)
    console {
        putsRaw("athanor: userboot: athanor/userboot is "); putDecRaw(file.length); putsRaw(" bytes, "); putDecRaw(segments)
        putsRaw(" segments, entry "); putHexRaw(entry); putsRaw("\n")
    }
    Scheduler.enqueue(t, on: 0)
#if arch(arm64)
    threadUnitTicks = arch_cntfrq() / 1000
    gicEnableTimer(0)
    wr(wakeAddress, 1)                                                                          // a Line taken on another core wakes this one by SGI
    unsafe NativeWorld.store(interruptsEverywhere(), 1, .release)                               // the other cores take the Lines steered to them
    arch_sev()
#else
    Crucible.startLapic()
#endif
    guard let frameMem = FrameTable.alloc() else { fail("frame"); return }
    abiMode = 3
    guard Kernel.begin(core: 0, frame: frameMem) == .resume else { fail("begin"); return }
    userbootDomain = dom
    guard userCoresStart(cores) else { fail("frames"); return }                                 // a trap frame for each other core, which then runs threads too
    watchdogStart()
    armSlice(0)
    arch_run_frame(frameMem)                                                                    // returns when the core has nothing left to run
    // Nothing to run is not the end while the program lives: its threads wait for an interrupt, a deadline or a call. The core sleeps until one comes.
    while Domain.state(dom) < 2, Domain.liveThreads(dom) > 0 {
        if Kernel.begin(core: 0, frame: frameMem) == .resume { armSlice(0); arch_run_frame(frameMem); continue }
        Deadlines.program(0)
#if arch(arm64)
        arch_wfi(); warmCheck(); Crucible.stopTimer(); drainInterrupts()                     // the timer first: its level stays up until it is stopped, and the drain would take it forever
#else
        arch_idle(); warmCheck()
#endif
        Crucible.stopTimer(); Kernel.expire(0)
    }
    Watchdog.watchLockups(nil)                                                                  // no looks at cores that are stopping
    Crucible.stopTimer()
    userCoresStop(cores)                                                                        // each is out of the kernel: a reap one of them was at is done
    userbootDomain = 0
#if arch(arm64)
    unsafe NativeWorld.store(interruptsEverywhere(), 0, .release)
    kickAll(0)
    wr(wakeAddress, 0)
#endif
    abiMode = 0
    Crucible.activateBoot()
    let state = Domain.state(dom), code = Domain.exitCode(dom), live = Domain.liveThreads(dom)
    var ran: UInt64 = 0, c: UInt64 = 0                                                          // the cores that switched to a thread at least once
    while c < cores { if Scheduler.switches(Int(c)) > 0 { ran += 1 }; c += 1 }
    console { putsRaw("athanor: userboot: threads ran on "); putDecRaw(ran); putsRaw(" of "); putDecRaw(coresOnline); putsRaw(" cores\n") }
    Sample.stop()
    Log.unshare()
    FrameTable.free(frameMem)
    SchedContext.release(sched)
#if !ATHANOR_RELEASE
    callStatusReport()
#if arch(arm64)
    userWaitsReport(cores)
#endif
#endif
    Kernel.teardown()
    Scheduler.shutdown()
    let leaked = free0 &- FrameTable.freeFrames
    console {
        putsRaw("athanor: userboot: its domain ended ("); putsRaw(state == 3 ? "reaped" : "NOT REAPED"); putsRaw("), exit code ")
        putDecRaw(code); putsRaw(", "); putDecRaw(live); putsRaw(" threads left, "); putDecRaw(leaked); putsRaw(" frames leaked\n")
    }
}

#if !ATHANOR_RELEASE
/// The debug build's list of what each call returned this boot (CallStatuses): `athanor: call N returned S ...` for each call that ran, the statuses in
/// decimal (31: a value past the last status), then how many calls ran. The boot check holds it against kernel/tests/call-statuses.txt.
func callStatusReport() {
    var number: UInt64 = 0, calls: UInt64 = 0
    while number < CallStatuses.calls {
        let bits = CallStatuses.seen(number)
        if bits != 0 {
            calls += 1
            console {
                putsRaw("athanor: call "); putDecRaw(number); putsRaw(" returned")
                var s: UInt64 = 0
                while s < CallStatuses.statuses { if bits & (1 << s) != 0 { putsRaw(" "); putDecRaw(s) }; s += 1 }
                putsRaw("\n")
            }
        }
        number += 1
    }
    console { putsRaw("athanor: call statuses: "); putDecRaw(calls); putsRaw(" calls returned\n") }
}
#endif
