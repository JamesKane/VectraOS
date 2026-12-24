// [BM] The first calls from EL0: the boot core runs an EL0 program (arch/arm64/abi_test.S) against a capability table the core
// built in two frames, in a domain that holds nothing but the program's two pages, and the kernel's lower-EL trap hands its `svc`s to the core's dispatcher (core/Syscall.swift).
// While the test runs, `abiMode` routes the exception to `abiSyscall`; the harness's own numbers are not the ABI's.
import KernelC

nonisolated(unsafe) var abiMode: UInt64 = 0
nonisolated(unsafe) var abiTable: UInt64 = 0
nonisolated(unsafe) var abiArena: UInt64 = 0
/// Where the test program expects its data (abi_test.S's DATA); its code is position independent.
let abiUserData: UInt64 = 0x20_0010_0000

/// Boot core, once, after the frame table. Does nothing without one (QEMU's -kernel has no handoff, so no frames from it).
func abiSelfTest() {
    guard hasLoader(), let arenaPage = FrameTable.alloc(), let tablePage = FrameTable.alloc() else { return }
    guard Arena.format(at: arenaPage, bytes: 4096, kind: .supply) != nil, CapTable.format(at: tablePage, bytes: 4096) != nil,
          let live = Arena.allocate(arenaPage, data: 7), let dead = Arena.allocate(arenaPage, data: 8),
          let h = CapTable.install(tablePage, kind: .endpoint, index: live.index, objectGeneration: live.generation,
                                   rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits)),
          let hd = CapTable.install(tablePage, kind: .endpoint, index: dead.index, objectGeneration: dead.generation, rights: .grant) else {
        console { putsRaw("athanor: EL0 ABI test: setup failed\n") }
        return
    }
    Arena.destroy(arenaPage, dead.index, generation: dead.generation)                      // hd now names a dead object
    abiTable = tablePage; abiArena = arenaPage
    // The program's memory: a page of code and a page of data, eager, as nothing answers a fault here.
    let rx = Access(bits: 5), rw = Access(bits: 3)
    let start = arch_abi_blob_start(), bytes = arch_abi_blob_end() &- start
    guard bytes <= 4096, let memories = FrameTable.alloc(), Arena.format(at: memories, bytes: 4096, kind: .memory) != nil, let rec = Domain.create(),
          let code = MemoryObject.create(memories, pages: 1, eager: true), let data = MemoryObject.create(memories, pages: 1, eager: true) else {
        console { putsRaw("athanor: EL0 ABI test: setup failed\n") }
        return
    }
    let ch = MemoryObject.header(Arena.data(memories, code.index)), dh = MemoryObject.header(Arena.data(memories, data.index))
    let (s1, at) = Domain.map(rec, header: ch, objectPages: 1, offset: 0, pages: 1, hint: 0, access: rx, ceiling: rx, eager: true)
    let (s2, _) = Domain.map(rec, header: dh, objectPages: 1, offset: 0, pages: 1, hint: abiUserData, access: rw, ceiling: rw, eager: true)
    if s1 == .ok, s2 == .ok {
        let codeFrame = UInt64(CorePages.lookup(ch, 0)) << 12, dataFrame = UInt64(CorePages.lookup(dh, 0)) << 12          // through the direct map
        var i: UInt64 = 0
        while i < bytes { Crucible.writeWord(codeFrame + i, Crucible.readWord(start + i)); i += 8 }
        Crucible.writeWord(dataFrame, h.raw); Crucible.writeWord(dataFrame + 8, hd.raw)
        arch_sync_icache(codeFrame, bytes)
        Crucible.activate(Domain.root(rec))
        abiMode = 1
        arch_run_user(at, abiUserData + 4096)
        abiMode = 0
        Crucible.activateBoot()
    } else { console { putsRaw("athanor: EL0 ABI test: setup failed\n") } }
    MemoryObject.destroy(memories, code.index, generation: code.generation); MemoryObject.destroy(memories, data.index, generation: data.generation)
    Domain.destroy(rec)
    FrameTable.free(memories); FrameTable.free(arenaPage); FrameTable.free(tablePage)
}

/// An `svc` from the test program: number in x8, arguments x0..x2, status in x0, results x1..x3.
func abiSyscall(_ frame: UInt64) {
    let number = Crucible.callNumber(frame)
    if number == 0xff {                                       // the test's report; not part of the ABI
        let passed = Crucible.argument(frame, 0), total = Crucible.argument(frame, 1)
        if abiMode == 2 { console { putsRaw("athanor: EL0 address space: "); putDecRaw(passed); putsRaw(" of "); putDecRaw(total); putsRaw(" checks passed\n") }; arch_leave_user() }
        console { putsRaw("athanor: EL0 ABI test: "); putDecRaw(passed); putsRaw(" of "); putDecRaw(total); putsRaw(" checks passed\n") }
        arch_leave_user()
    }
    let r = Syscall.dispatch(table: abiTable, arena: { _ in abiArena }, number: number, Crucible.argument(frame, 0), Crucible.argument(frame, 1),
                             Crucible.argument(frame, 2), Crucible.argument(frame, 3), Crucible.argument(frame, 4), Crucible.argument(frame, 5))
    Crucible.setResult(frame, 0, UInt64(r.status.rawValue)); Crucible.setResult(frame, 1, r.r1); Crucible.setResult(frame, 2, r.r2); Crucible.setResult(frame, 3, r.r3)
}
