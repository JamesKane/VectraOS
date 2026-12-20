// [BM] The first calls from EL0: the boot core runs an EL0 program (arch/arm64/abi_test.S) against a capability table the core
// built in two frames, and the kernel's lower-EL trap hands its `svc`s to the core's dispatcher (core/Syscall.swift).
// While the test runs, `abiMode` routes the exception to `abiSyscall`; the harness's own numbers are not the ABI's.
import KernelC

nonisolated(unsafe) var abiMode: UInt64 = 0
nonisolated(unsafe) var abiTable: UInt64 = 0
nonisolated(unsafe) var abiArena: UInt64 = 0
#if arch(x86_64)
let abiUserBase: UInt64 = 0x20_0000_0000, abiUserData: UInt64 = 0x20_0010_0000      // the user window's first GiB, which start.S maps onto the user block
#else
let abiUserBase: UInt64 = 0x8000_0000, abiUserData: UInt64 = 0x8010_0000
#endif

/// Boot core, once, after the frame table. Does nothing without one (QEMU's -kernel has no handoff, so no frames from it).
func abiSelfTest() {
    guard hasLoader(), let arenaPage = FrameTable.alloc(), let tablePage = FrameTable.alloc() else { return }
    guard Arena.format(at: arenaPage, bytes: 4096, kind: .doorbell) != nil, CapTable.format(at: tablePage, bytes: 4096) != nil,
          let live = Arena.allocate(arenaPage, data: 7), let dead = Arena.allocate(arenaPage, data: 8),
          let h = CapTable.install(tablePage, kind: .endpoint, index: live.index, objectGeneration: live.generation,
                                   rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits)),
          let hd = CapTable.install(tablePage, kind: .endpoint, index: dead.index, objectGeneration: dead.generation, rights: .grant) else {
        console { putsRaw("athanor: EL0 ABI test: setup failed\n") }
        return
    }
    Arena.destroy(arenaPage, dead.index, generation: dead.generation)                      // hd now names a dead object
    abiTable = tablePage; abiArena = arenaPage
    let start = arch_abi_blob_start(), bytes = arch_abi_blob_end() &- start
    var i: UInt64 = 0
    while i < bytes { Crucible.writeWord(abiUserBase + i, Crucible.readWord(start + i)); i += 8 }
    Crucible.writeWord(abiUserData, h.raw); Crucible.writeWord(abiUserData + 8, hd.raw)
    arch_sync_icache(abiUserBase, bytes)
    abiMode = 1
    arch_run_user(abiUserBase, abiUserBase + 0x20_0000)
    abiMode = 0
    FrameTable.free(arenaPage); FrameTable.free(tablePage)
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
