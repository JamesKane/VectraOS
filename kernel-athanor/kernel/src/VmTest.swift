// [BM] The first user address space: the boot core builds a Domain with three Memory objects (code, four zero-filled pages, one
// read-only page), runs an EL0 program in it (arch/arm64/vm_test.S) under its own TTBR0 and ASID, fills its pages on touch,
// refuses two faults, and then gives everything back and counts the frames. `abiMode` 2 routes the program's faults and its report here.
import KernelC

nonisolated(unsafe) var vmDomain: UInt64 = 0
nonisolated(unsafe) var vmRefused: UInt64 = 0

func vmSelfTest() {
    guard hasLoader(), let arena = FrameTable.alloc() else { return }
    guard Arena.format(at: arena, bytes: 4096, kind: .memory) != nil else { return }
    let free0 = FrameTable.freeFrames
    func fail(_ why: StaticString) { console { putsRaw("athanor: EL0 address space: setup failed: "); putsRaw(why); putsRaw("\n") } }
    guard let rec = Domain.create(),
          let code = MemoryObject.create(arena, pages: 1, eager: true), let data = MemoryObject.create(arena, pages: 4, eager: false),
          let ro = MemoryObject.create(arena, pages: 1, eager: false) else { fail("objects"); return }
    let ch = MemoryObject.header(Arena.data(arena, code.index)), dh = MemoryObject.header(Arena.data(arena, data.index))
    let rh = MemoryObject.header(Arena.data(arena, ro.index))
    let rx = Access(bits: 5), rw = Access(bits: 3)
    let (s1, at) = Domain.map(rec, header: ch, objectPages: 1, offset: 0, pages: 1, hint: 0, access: rx, ceiling: rx, eager: true)
    let (s2, d) = Domain.map(rec, header: dh, objectPages: 4, offset: 0, pages: 4, hint: 0, access: rw, ceiling: rw, eager: false)
    let (s3, r) = Domain.map(rec, header: rh, objectPages: 1, offset: 0, pages: 1, hint: 0, access: .read, ceiling: .read, eager: false)
    guard s1 == .ok, s2 == .ok, s3 == .ok, d == at + 0x1000, r == at + 0x5000 else { fail("mappings"); return }
    // The program, into the code page's frame (the direct map), then made visible to instruction fetch.
    let start = arch_vm_blob_start(), bytes = arch_vm_blob_end() &- start
    let frame = UInt64(CorePages.lookup(ch, 0)) << 12
    var i: UInt64 = 0
    while i < bytes { Crucible.writeWord(frame + i, Crucible.readWord(start + i)); i += 8 }
    arch_sync_icache(frame, bytes)
    vmDomain = rec; vmRefused = 0
    Crucible.activate(Domain.root(rec))
    abiMode = 2
    arch_run_user(at, 0)
    abiMode = 0
    Crucible.activateBoot()
    // What the kernel can see of what the program did, through the frames behind its pages.
    let wrote = Crucible.translate(Domain.root(rec), d + 0x1000).map { Crucible.readWord($0.pa) } ?? ~0
    let page3 = Crucible.translate(Domain.root(rec), d + 0x3000).map { Crucible.readWord($0.pa) } ?? ~0
    let untouched = Crucible.translate(Domain.root(rec), d) == nil   // page 0 is never touched: never there
    let roPage = Crucible.translate(Domain.root(rec), r).map { Crucible.readWord($0.pa) } ?? ~0
    MemoryObject.destroy(arena, code.index); MemoryObject.destroy(arena, data.index); MemoryObject.destroy(arena, ro.index)
    Domain.destroy(rec)
    FrameTable.free(arena)
    let leaked = free0 &+ 1 &- FrameTable.freeFrames           // the arena frame was taken before free0 was read
    console {
        putsRaw("athanor: EL0 address space: kernel sees "); putHexRaw(wrote); putsRaw(" and "); putHexRaw(page3)
        putsRaw(", untouched pages "); putsRaw(untouched ? "absent" : "PRESENT"); putsRaw(", read-only page "); putHexRaw(roPage)
        putsRaw(", "); putDecRaw(vmRefused); putsRaw(" faults refused, "); putDecRaw(leaked); putsRaw(" frames leaked\n")
    }
}

/// A data abort from the program: fill the page if a mapping allows the access, else refuse it and step over the instruction.
func vmFault(_ frame: UnsafeMutablePointer<UInt64>, esr: UInt64) {
    let write = esr & (1 << 6) != 0
    let dfsc = esr & 0x3f
    let translation = dfsc >= 4 && dfsc <= 7
    if translation, Domain.fault(vmDomain, arch_far() & ~4095, want: write ? .write : .read) { return }
    vmRefused += 1
    unsafe frame[32] = unsafe frame[32] &+ 4                  // elr: past the faulting load or store
}
