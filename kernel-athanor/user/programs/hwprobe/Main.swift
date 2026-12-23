// [BM] hwprobe: finds the QEMU `edu` device through leased windows alone: the RSDP and the MCFG table (firmware memory), the PCI
// configuration space its allocations decode (ECAM, through the PCI library), the device's BAR0, and its registers (the identification and
// the liveness check). A machine without edu (not QEMU) skips the checks, saying so. Before them it says how each SMMUv3 the IORT names was
// left by firmware (CR0, GBPA and, for each NVMe controller, its stream table entry), read only. It holds the root lease: it tests the
// lease's own operations (ath-lease(2)), as no driver may.
import DevMgrPCI
import Sys

func hex(_ v: UInt64) -> String { String(v, radix: 16) }

func hex0x(_ v: UInt64) -> String { "0x" + String(v, radix: 16) }

func word(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
    var v: UInt64 = 0, i = n - 1
    while i >= 0 { if at + i < b.count { v = v << 8 | UInt64(b[at + i]) }; i -= 1 }
    return v
}

/// Each SMMUv3 node of the IORT: its registers' base.
func smmus(_ pci: PCIBus) -> [UInt64] {
    guard let iort = try? pci.acpiTable(0x5452_4f49) else { return [] }
    var out: [UInt64] = []
    let count = Int(word(iort, 36, 4))
    var at = Int(word(iort, 40, 4)), n = 0
    while n < count, at + 24 <= iort.count {
        let type = iort[at], length = Int(word(iort, at + 1, 2))
        if type == 4 { out.append(word(iort, at + 16, 8)) }
        guard length > 0 else { break }
        at += length; n += 1
    }
    return out
}

/// How firmware left an SMMUv3 (registers read, nothing written), and the stream table entry of each requester id given (the IORT routes the
/// Sky1's requester ids one to one into its PCIe unit).
func reportSmmu(_ pci: PCIBus, _ base: UInt64, _ requesters: [UInt64]) {
    guard let r = try? pci.window(base, 0x1000) else { Log.write("athanor: hwprobe: smmu at " + hex0x(base) + ": registers not mapped\n"); return }
    let cr0 = mmioRead(r + 0x20, width: 4), gbpa = mmioRead(r + 0x44, width: 4)
    let strtab = mmioRead(r + 0x80, width: 4) | mmioRead(r + 0x84, width: 4) << 32, cfg = mmioRead(r + 0x88, width: 4)
    Log.write("athanor: hwprobe: smmu at " + hex0x(base) + ": SMMUEN " + String(cr0 & 1) + ", CR0 " + hex0x(cr0) + ", GBPA " + hex0x(gbpa)
              + ", stream table " + hex0x(strtab & 0x000f_ffff_ffff_ffc0) + " format " + String(cfg >> 16 & 3) + " log2size " + String(cfg & 0x3f) + "\n")
    guard cr0 & 1 != 0, cfg >> 16 & 3 == 0 else { return }
    let table = strtab & 0x000f_ffff_ffff_ffc0
    for sid in requesters where sid < 1 << (cfg & 0x3f) {
        guard let e = try? pci.window(table + sid * 64, 64) else {
            Log.write("athanor: hwprobe: smmu stream " + hex0x(sid) + ": its entry is not readable\n"); continue
        }
        let w0 = mmioRead(e, width: 4), w1 = mmioRead(e + 4, width: 4)
        let config = w0 >> 1 & 7
        let kind = w0 & 1 == 0 ? "invalid (aborts)" : config == 4 ? "bypass" : config == 0 ? "abort" : config & 1 != 0 ? "stage 1 translates" : "stage 2 translates"
        Log.write("athanor: hwprobe: smmu stream " + hex0x(sid) + ": " + kind + ", words " + hex0x(w0) + " " + hex0x(w1) + "\n")
    }
}

/// A window on `[phys, phys + length)` mapped here: the address of `phys`.
func map(_ lease: borrowing Handle, _ phys: UInt64, _ length: UInt64) throws(Status) -> UInt64 {
    let base = phys & ~4095
    let size = (phys + length + 4095) & ~4095 - base
    let w = try Lease.window(lease, base: base, length: size)
    let at = try Windows.map(w, length: size)
    _ = w.release()                                                                       // the mapping stays
    return at + (phys & 4095)
}

/// What a stray reader touches (a destroyed window's page), and the endpoint it calls if the read came back instead of faulting.
nonisolated(unsafe) var strayAt: UInt64 = 0
nonisolated(unsafe) var strayEndpoint: UInt64 = 0

/// Reads a destroyed window's page: the read faults, and the fault's verdict ends the thread. A read that returns calls the endpoint instead.
func strayRead(_ unused: UInt64) {
    _ = mmioRead32(strayAt)
    let buf = UInt64(UInt(bitPattern: malloc(64)!))
    _ = sys(Call.ipcCall, strayEndpoint, buf, 0, 1, 8)
    _ = sys(Call.threadExit, 0)
    while true {}
}

/// A window of edu's registers is mapped and read, then destroyed: a thread that touches the page afterwards faults on it (a translation
/// fault at that address, reported to this domain's fault endpoint, whose verdict ends the thread), and the window cannot be mapped again.
func destroyedWindowFaults(_ lease: borrowing Handle, bar0: UInt64, id: UInt32) throws(Status) -> Bool {
    let w = try Lease.window(lease, base: bar0, length: 4096)
    // Mapped high, at a hint: at the lowest free address, the page freed by the destroy is where the stray thread's own memory (its stack)
    // would be mapped next, and the stray read would land there instead of faulting.
    let placed = sys(Call.vmMap, Process.own, w.raw, 0, 4096, 0x70_0000_0000, Prot.read | Prot.write)
    try placed.check()
    let at = placed.r1
    guard mmioRead32(at) == id else { return false }
    let ep = sys(Call.endpointCreate)
    guard ep.status == 0, sys(Call.faultBind, Process.own, ep.r1).status == 0 else { return false }
    try Lease.destroy(w)
    strayAt = at; strayEndpoint = ep.r1
    let t = startThread(strayRead, 0)
    guard t != 0 else { return false }
    let buf = UInt64(UInt(bitPattern: malloc(64)!))
    let r = sys(Call.ipcRecv, ep.r1, buf, 8, 0)
    let fault = r.status == 0 && r.r3 >> 63 != 0
    let faulted = fault && load64(buf + 8) == 1 && load64(buf + 16) == at
    if r.status == 0 { _ = sys(Call.ipcReply, r.r1, buf, 0, fault ? 2 : 0) }            // a fault's verdict: end the thread
    var s = sys(Call.threadInfo, t)
    while s.status == 0, s.r1 != 4 { yieldSlice(); s = sys(Call.threadInfo, t) }
    _ = sys(Call.capClose, t)
    _ = sys(Call.faultBind, Process.own, 0); _ = sys(Call.capClose, ep.r1)
    free(UnsafeMutableRawPointer(bitPattern: UInt(buf)))
    return faulted && (try? Windows.map(w, length: 4096)) == nil
}

/// Windows' memory types on a page of the machine's flash (QEMU's, with edu), which nothing else maps: one Cached, read at an address no Device mapping allows; another type
/// over it refused, by the lease and by a parent that has been mapped; a parent of another type divided, and then never mapped; and a child that
/// goes with its parent, unmapped.
func windowTypes(_ lease: borrowing Handle) throws(Status) -> Bool {
    #if arch(arm64)
    let base: UInt64 = 0, at: UInt64 = 0x10                                                // the firmware's volume starts there
    #else
    let base: UInt64 = 0xffff_f000, at: UInt64 = 0xff0                                      // the reset vector
    #endif
    let busy: UInt64 = 0x0a
    let whole = try Lease.window(lease, base: base, length: 4096)
    guard sys(Call.lease, 1, lease.raw, base, 4096, WindowType.cached.rawValue).status == busy else { return false }
    guard sys(Call.lease, 1, whole.raw, 0, 4096, 3).status == 0x03, sys(Call.lease, 1, whole.raw, 4096, 4096, 0).status == 0x03 else { return false }
    let cached = try Windows.divide(whole, offset: 0, length: 4096, type: .cached)
    guard sys(Call.vmMap, Process.own, whole.raw, 0, 4096, 0, Prot.read).status == busy else { return false }
    let here = try Windows.map(cached, length: 4096, writable: false)
    let first = load8(here + at)
    var word: UInt64 = 0, i: UInt64 = 0
    while i < 4 { word |= load8(here + at + 1 + i) << (i * 8); i += 1 }
    guard UInt64(mmioRead32(here + at + 1)) == word else { return false }                   // unaligned
    // Mapped, it can have a child of its own type alone.
    guard sys(Call.lease, 1, cached.raw, 0, 4096, WindowType.writeCombine.rawValue).status == busy else { return false }
    let child = try Windows.divide(cached, offset: 0, length: 4096, type: .cached)
    // Its parent's parent ends, and it with them: its pages can then be a window of another type.
    try Lease.destroy(whole)
    guard (try? Windows.map(cached, length: 4096)) == nil, (try? Windows.map(child, length: 4096)) == nil, sys(Call.vmProtect, Process.own, here, 4096, Prot.read).status != 0 else { return false }
    let combined = try Lease.window(lease, base: base, length: 4096, type: .writeCombine)
    let again = try Windows.map(combined, length: 4096, writable: false)
    guard load8(again + at) == first else { return false }
    try Lease.destroy(combined)
    return true
}

/// A window's page is no buffer: a call that would read it, one that would write it and a wait on a word of it are refused, as an address with
/// nothing mapped is, and the registers are what they were.
func windowIsNoBuffer(_ registers: UInt64) -> Bool {
    guard let mine = malloc(64) else { return false }
    defer { free(mine) }
    let here = UInt64(UInt(bitPattern: mine)), invalid: UInt64 = 0x03
    store64(here, 0x5a5a)
    let was = mmioRead32(registers + 4)
    let reads = sys(Call.debug, 6, Process.own, registers, here, 1).status == invalid && sys(Call.logWrite, registers, 8).status == invalid
    let writes = sys(Call.debug, 6, Process.own, here, registers, 1).status == invalid
    let waits = sys(Call.addrWait, registers, 0, 1).status == invalid
    return reads && writes && waits && load64(here) == 0x5a5a && mmioRead32(registers + 4) == was
}

/// mem_create's contiguous flag through a Stream: a run is zeroed, aligned and consecutive by the addresses ATTACH lists; one the pool cannot hold is
/// `noMemory`, a bad alignment or no pages `invalid`, a stream without MANAGE `noRights`. A run goes back to the pool when it is let go.
func contiguousMemory(_ stream: borrowing Handle) throws(Status) -> Bool {
    let flag: UInt64 = 1 << 4
    guard let list = malloc(8 * 512) else { return false }
    defer { free(list) }
    let addresses = unsafe list.assumingMemoryBound(to: UInt64.self)
    func made(_ pages: UInt64, _ align: UInt64) -> UInt64 { sys(Call.memCreate, pages, flag, 0, 0, stream.raw, align).status }
    let weak = sys(Call.capCopy, stream.raw, 1 << 2)                                      // INSPECT
    guard weak.status == 0, sys(Call.memCreate, 1, flag, 0, 0, weak.r1, 0).status == 2 else { return false }
    _ = sys(Call.capClose, weak.r1)
    guard made(0, 0) == 3, made(1, 11) == 3, made(1, 64) == 3, made(1 << 20, 0) == 5, made(1, 40) == 5 else { return false }
    do {
        let memory = try Memory.contiguous(pages: 5, alignLog2: 16, stream: stream)
        let info = sys(Call.capInfo, memory.raw)
        guard info.r3 == 5 | 4 << 60 else { return false }
        let at = try Memory.map(memory, length: 5 * 4096, Prot.read | Prot.write)
        var k: UInt64 = 0
        while k < 5 * 4096 { if load64(at + k) != 0 { return false }; store64(at + k, ~k); k += 8 }
        guard try Stream.attach(stream, memory, length: 5 * 4096, addresses: addresses) == 5 else { return false }
        var i = 0
        while i < 5 { guard unsafe addresses[i] == addresses[0] + UInt64(i) * 4096 else { return false }; i += 1 }
        guard unsafe addresses[0] & 0xffff == 0 else { return false }
        try Memory.unmap(at, length: 5 * 4096)
        try Stream.detach(stream, memory, length: 5 * 4096)
    }
    var round = 0
    while round < 5 {                                                                    // a quarter of the largest pool each: more than it holds, were one lost
        let r = sys(Call.memCreate, 8192, flag, 0, 0, stream.raw, 0)
        guard r.status == 0, sys(Call.capClose, r.r1).status == 0 else { return false }
        round += 1
    }
    return true
}

/// Two runs of a 4K image's 8100 pages, held at once with a small one made between them, as a display engine and the drivers beside it hold them:
/// each is one run by the addresses ATTACH lists, neither meets the other, and what is written at both ends of each stays. `false` for a wrong run;
/// `noMemory` where the pool is too small for them (a 64 MiB one with anything else in it is).
func twoImages(_ stream: borrowing Handle) throws(Status) -> Bool {
    let pages: UInt64 = 8100, step: UInt64 = 512
    guard let list = malloc(8 * 512) else { return false }
    defer { free(list) }
    let addresses = unsafe list.assumingMemoryBound(to: UInt64.self)
    let first = try Memory.contiguous(pages: pages, stream: stream)
    let small = try Memory.contiguous(pages: 5, stream: stream)
    let second = try Memory.contiguous(pages: pages, stream: stream)
    let a = try runStart(stream, first, pages, step, addresses), b = try runStart(stream, second, pages, step, addresses), bytes = pages * 4096
    guard a != 0, b != 0, a + bytes <= b || b + bytes <= a else { return false }
    let x = try Memory.map(first, length: bytes, Prot.read | Prot.write), y = try Memory.map(second, length: bytes, Prot.read | Prot.write)
    store64(x, 1); store64(x + bytes - 8, 2); store64(y, 3); store64(y + bytes - 8, 4)
    guard load64(x) == 1, load64(x + bytes - 8) == 2, load64(y) == 3, load64(y + bytes - 8) == 4 else { return false }
    try Memory.unmap(x, length: bytes); try Memory.unmap(y, length: bytes)
    _ = consume small
    return true
}

/// Where the run of `memory`'s pages starts, by the addresses ATTACH lists `step` pages at a time; 0 when it is not one run. Leaves it detached.
func runStart(_ stream: borrowing Handle, _ memory: borrowing Handle, _ pages: UInt64, _ step: UInt64, _ addresses: UnsafeMutablePointer<UInt64>) throws(Status) -> UInt64 {
    var at: UInt64 = 0, base: UInt64 = 0
    while at < pages {
        let n = min(step, pages - at)
        guard try Stream.attach(stream, memory, offset: at * 4096, length: n * 4096, addresses: addresses) == n else { return 0 }
        if at == 0 { base = unsafe addresses[0] }
        var i: UInt64 = 0
        while i < n { guard unsafe addresses[Int(i)] == base + (at + i) * 4096 else { return 0 }; i += 1 }
        try Stream.detach(stream, memory, offset: at * 4096, length: n * 4096)
        at += n
    }
    return base
}

/// mem_create's uncached flag, alone and with the contiguous one: the pages are zero, take what is written, and are the stream's to attach; a buffer
/// there is refused, and so is the flag without MANAGE on a stream, or with another kind's.
func uncachedMemory(_ stream: borrowing Handle) throws(Status) -> Bool {
    guard let list = malloc(64) else { return false }
    defer { free(list) }
    let flag: UInt64 = 1 << 5, addresses = unsafe list.assumingMemoryBound(to: UInt64.self)
    for bad in [flag | 2, flag | 4, flag | 8] as [UInt64] { guard sys(Call.memCreate, 1, bad, 0, 0, stream.raw, 0).status == 3 else { return false } }
    guard sys(Call.memCreate, 1, flag, 0, 0, 0, 0).status == 1, sys(Call.memCreate, 0, flag, 0, 0, stream.raw, 0).status == 3 else { return false }
    var round = 0
    while round < 2 {
        let memory = round == 0 ? try Memory.uncached(pages: 3, stream: stream) : try Memory.contiguous(pages: 3, uncached: true, stream: stream)
        guard sys(Call.capInfo, memory.raw).r3 == 3 | (round == 0 ? 8 : 12) << 60 else { return false }
        let at = try Memory.map(memory, length: 3 * 4096, Prot.read | Prot.write)
        var k: UInt64 = 0
        while k < 3 * 4096 { if load64(at + k) != 0 { return false }; store64(at + k, ~k); k += 8 }
        k = 0
        while k < 3 * 4096 { if load64(at + k) != ~k { return false }; k += 8 }
        guard sys(Call.logWrite, at, 8).status == 3 else { return false }
        guard try Stream.attach(stream, memory, length: 3 * 4096, addresses: addresses) == 3 else { return false }
        try Memory.unmap(at, length: 3 * 4096)
        try Stream.detach(stream, memory, length: 3 * 4096)
        round += 1
    }
    return true
}

/// REACH: a stream that addresses 64 MiB of RAM, the ones `near` is in, at an offset. Contiguous memory for it comes from there and is attached at the
/// device's addresses; a memory from the pool, elsewhere, is refused; the reach narrows, and not while something is attached.
func reachChecked(_ lease: borrowing Handle, near: UInt64, pool: borrowing Handle, poolAt: UInt64) throws(Status) -> Bool {
    let size: UInt64 = 64 << 20, base = near & ~(size - 1), device: UInt64 = 0x1000_0000
    if poolAt >= base, poolAt < base + size { return true }                                   // nothing outside to try with
    guard let list = malloc(64) else { return false }
    defer { free(list) }
    let addresses = unsafe list.assumingMemoryBound(to: UInt64.self), invalid: UInt64 = 0x03
    let stream = try Stream.make(lease, requester: 0)
    func reach(_ b: UInt64, _ n: UInt64, _ d: UInt64) -> UInt64 { sys(Call.lease, LeaseOp.reach, stream.raw, b, n, d).status }
    guard reach(base + 1, size, device) == invalid, reach(base, 0, device) == invalid else { return false }
    try Stream.reach(stream, base: base, length: size, deviceBase: device)
    guard reach(base, 2 * size, device) == invalid, reach(base, size, 0) == invalid else { return false }          // wider, and at another offset
    guard (try? Stream.attach(stream, pool, length: 4096, addresses: addresses)) == nil else { return false }
    let mine = try Memory.contiguous(pages: 4, stream: stream)
    guard try Stream.attach(stream, mine, length: 4 * 4096, addresses: addresses) == 4 else { return false }
    let first = unsafe addresses[0]
    guard first >= device, first + 4 * 4096 <= device + size, unsafe addresses[3] == first + 3 * 4096 else { return false }
    guard reach(base, size / 2, device) == 0x0a else { return false }                         // busy
    try Stream.detach(stream, mine, length: 4 * 4096)
    guard reach(base, size / 2, device) == 0 else { return false }
    try Lease.destroy(stream)
    return true
}

/// Call 37, twice: 32 bytes each time, not all zero, and not the same.
func randomDiffers() -> Bool {
    let a = sys(Call.random), b = sys(Call.random)
    return a.status == 0 && b.status == 0 && a.r1 | a.r2 | a.r3 | a.r4 != 0 && (a.r1 != b.r1 || a.r2 != b.r2 || a.r3 != b.r3 || a.r4 != b.r4)
}

/// Lease op 19 NOTIFY: a lease derived from the root, its end told to a Signal a Wait_Set watches: bit 0 when END makes it quiescing, bit 1 when
/// DONE severs it. Each is there at once (a poll), as the raise is part of the call that ends the lease.
func leaseNotices(_ lease: borrowing Handle) -> Bool {
    let child = sys(Call.lease, 17, lease.raw, 0), sig = sys(Call.signalCreate), set = sys(Call.waitsetCreate, 0)
    guard child.status == 0, sig.status == 0, set.status == 0, sys(Call.waitsetWatch, set.r1, sig.r1, 3, 0x5157).status == 0 else { return false }
    let buf = UInt64(UInt(bitPattern: malloc(64)!))
    defer { free(UnsafeMutableRawPointer(bitPattern: UInt(buf))); _ = sys(Call.capClose, set.r1); _ = sys(Call.capClose, sig.r1); _ = sys(Call.capClose, child.r1) }
    guard sys(Call.lease, LeaseOp.notify, child.r1, sig.r1, 1, 2).status == 0 else { return false }
    guard sys(Call.waitsetWait, set.r1, buf, 1, 1).status == 4 else { return false }                      // held: nothing yet
    guard sys(Call.lease, 9, child.r1, 0).status == 0x0a else { return false }                            // END: busy, quiescing
    let q = sys(Call.waitsetWait, set.r1, buf, 1, 1)
    guard q.status == 0, q.r1 == 1, load64(buf) == 0x5157, load64(buf + 8) == 1 else { return false }
    guard sys(Call.lease, 10, child.r1).status == 0 else { return false }                                // DONE: severed
    let c = sys(Call.waitsetWait, set.r1, buf, 1, 1)
    return c.status == 0 && c.r1 == 1 && load64(buf + 8) == 2 && sys(Call.lease, 11, child.r1).r1 == 2
}

#if arch(x86_64)
nonisolated(unsafe) var strayPort: UInt64 = 0

/// Reads a port this domain was not given: the `in` faults (a general-protection fault, reported to the fault endpoint, whose verdict ends the
/// thread). An `in` that returns calls the endpoint instead.
func strayPortRead(_ unused: UInt64) {
    _ = ioRead8(strayPort)
    let buf = UInt64(UInt(bitPattern: malloc(64)!))
    _ = sys(Call.ipcCall, strayEndpoint, buf, 0, 1, 8)
    _ = sys(Call.threadExit, 0)
    while true {}
}
#endif

/// Lease op 18 PORTS. amd64: the CMOS clock's two ports (0x70, 0x71) granted to this domain, its seconds register read through them, the console's
/// UART refused, and a read of a port outside them (0x61) a fault at the `in`. arm64 has no ports: `unsupported`. nil if a check failed.
func portsChecked(_ lease: borrowing Handle) -> String? {
#if arch(x86_64)
    guard sys(Call.lease, LeaseOp.ports, lease.raw, Process.own, 0x70, 2).status == 0 else { return nil }
    guard sys(Call.lease, LeaseOp.ports, lease.raw, Process.own, 0x3f8, 8).status == 2 else { return nil }                // the console: no rights
    ioWrite8(0x70, 0x00)                                                                                     // register 0: the seconds
    let seconds = UInt64(ioRead8(0x71))
    let ep = sys(Call.endpointCreate)
    guard ep.status == 0, sys(Call.faultBind, Process.own, ep.r1).status == 0 else { return nil }
    strayPort = 0x61; strayEndpoint = ep.r1
    let t = startThread(strayPortRead, 0)
    guard t != 0 else { return nil }
    let buf = UInt64(UInt(bitPattern: malloc(64)!))
    let r = sys(Call.ipcRecv, ep.r1, buf, 8, 0)
    let fault = r.status == 0 && r.r3 >> 63 != 0
    let gp = fault && load64(buf + 8) == 2 && load64(buf + 40) >> 32 == 13                                  // a permission fault, vector 13
    if r.status == 0 { _ = sys(Call.ipcReply, r.r1, buf, 0, fault ? 2 : 0) }
    var s = sys(Call.threadInfo, t)
    while s.status == 0, s.r1 != 4 { yieldSlice(); s = sys(Call.threadInfo, t) }
    _ = sys(Call.capClose, t)
    _ = sys(Call.faultBind, Process.own, 0); _ = sys(Call.capClose, ep.r1)
    free(UnsafeMutableRawPointer(bitPattern: UInt(buf)))
    guard gp else { return nil }
    return "athanor: hwprobe: the CMOS clock's seconds (" + hex0x(seconds) + ") read through the ports 0x70-0x71 a lease gave, the console's refused, and an in on 0x61 faulted to the fault endpoint\n"
#else
    return sys(Call.lease, LeaseOp.ports, lease.raw, Process.own, 0x70, 2).status == 6 ? "athanor: hwprobe: PORTS is unsupported: no I/O ports here\n" : nil
#endif
}

/// Waits until edu says its DMA is done (the run bit clear and its interrupt cause, 0x100, raised), then clears the cause and acks the Line. A Line can
/// deliver an event with nothing behind it (a level interrupt the controller delivered once more as the previous one ended, while the device's cause is
/// already clear): the device is what says the work is done, so such an event is acked and waited past, as any driver's handler does.
func dmaDone(_ set: borrowing Handle, _ line: borrowing Handle, _ regs: UInt64) throws(Status) -> Bool {
    while true {
        var events = Events()
        try WaitSet.wait(set, into: &events)
        guard events.count == 1 else { return false }
        if mmioRead32(regs + 0x98) & 1 == 0, mmioRead32(regs + 0x24) & 0x100 != 0 {
            mmioWrite32(regs + 0x64, 0x100); try Line.ack(line)
            return true
        }
        try Line.ack(line)                                                                  // not yet: unmask it, and the real one comes
    }
}

func run() throws(Status) -> UInt64 {
    let rsdp = try Lease.rsdp()
    let lease = try Lease.root()
    guard rsdp != 0 else { return 1 }
    guard randomDiffers() else { return 0x30 }
    Log.write("athanor: hwprobe: random answered 32 bytes twice, and they differ\n")
    guard leaseNotices(lease) else { return 0x31 }
    Log.write("athanor: hwprobe: a derived lease's end raised its holder's signal, seen by a Wait_Set: quiescing, then clear\n")
    guard let ports = portsChecked(lease) else { return 0x32 }
    Log.write(ports)
    // The RSDP, read through a window; the MCFG's allocations and the functions they reach, through the PCI library (its one MCFG reader).
    let r = try map(lease, rsdp, 36)
    guard deviceRead8(r) == 0x52, deviceRead8(r + 1) == 0x53, deviceRead8(r + 2) == 0x44, deviceRead8(r + 3) == 0x20 else { return 2 }       // "RSD "
    let bus = try PCIBus(lease: Lease.root())
    guard let first = bus.ranges.first else { return 4 }
    Log.write("athanor: hwprobe: ECAM at 0x" + hex(first.base) + "\n")
    for e in bus.ranges { Log.write("athanor: hwprobe: ECAM segment " + String(e.segment) + ", buses " + String(e.start) + "-" + String(e.end) + " at 0x" + hex(e.base) + "\n") }
    var nvme: [UInt64] = []
    for f in bus.functions where f.classCode == 0x01_08_02 { nvme.append(f.requester) }
    if !nvme.isEmpty { for base in smmus(bus) { reportSmmu(bus, base, nvme) } }
    // The ECAM guard: a window on a bus below the highest one at its base that no allocation decodes is refused. It is asked for, never touched.
    var hole: (base: UInt64, bus: UInt64)? = nil
    for e in bus.ranges where hole == nil {
        var top: UInt64 = 0
        for o in bus.ranges where o.base == e.base { top = max(top, o.end) }
        var b: UInt64 = 0
        while b <= top, hole == nil {
            if !bus.ranges.contains(where: { $0.base == e.base && $0.covers(b) }) { hole = (e.base, b) }
            b += 1
        }
    }
    if let hole {
        let r = sys(Call.lease, 1, lease.raw, hole.base + (hole.bus << 20), 4096)
        guard r.status == 0x02 else { return 51 }                                               // noRights
        Log.write("athanor: hwprobe: a window on ECAM bus " + String(hole.bus) + ", which no allocation decodes, was refused\n")
    } else {
        Log.write("athanor: hwprobe: every ECAM bus up to the last is decoded: no window to refuse\n")
    }
    guard let edu = bus.functions.first(where: { $0.vendor == 0x1234 && $0.device == 0x11e8 }) else {
        Log.write("athanor: hwprobe: skipped, no edu\n")                                     // not QEMU: the device every check below drives is not there
        return 0
    }
    let found = edu.config, device = edu.slot
    var bar = mmioRead32(found + 0x10)
    guard bar & 1 == 0 else { return 6 }                                                   // a memory BAR
    var bar0 = UInt64(bar & 0xffff_fff0)
    if bar & 6 == 4 { bar0 |= UInt64(mmioRead32(found + 0x14)) << 32 }
    guard bar0 != 0 else { return 7 }
    mmioWrite32(found + 4, mmioRead32(found + 4) & 0xffff | 6)                              // memory space and bus master
    let regs = try map(lease, bar0, 4096)
    let id = mmioRead32(regs)
    Log.write("athanor: hwprobe: edu at " + edu.place + ", BAR0 0x" + hex(bar0) + ", id 0x" + hex(UInt64(id)) + "\n")
    guard id & 0xff == 0xed else { return 8 }
    mmioWrite32(regs + 4, 0x1234_5678)
    guard mmioRead32(regs + 4) == ~0x1234_5678 else { return 9 }                           // the liveness register answers the complement
    // The device's interrupt, as a Line: raise it by its own register, wait for the event, read the time, clear its cause and ack.
#if arch(arm64)
    let number: UInt64 = 32 + 3 + (device % 4)                                              // QEMU virt: INTA of a slot, swizzled onto the 4 PCI SPIs
    let level = true, low = false
#else
    let number = UInt64(mmioRead32(found + 0x3c) & 0xff)                                    // firmware wrote the I/O APIC input here
    let level = true, low = true
#endif
    let set = try WaitSet.create()
    let line = try Line.make(lease, number: number, level: level, activeLow: low)
    try WaitSet.watch(set, line, mask: 1, cookie: 0x11e8)
    mmioWrite32(regs + 0x60, 0x100)                                                         // edu: raise interrupt 0x100
    var events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, events.cookie(0) == 0x11e8, events.bits(0) == 1 else { return 10 }
    let (when, count) = try Line.info(line)
    guard when != 0, count == 1, mmioRead32(regs + 0x24) == 0x100 else { return 11 }
    mmioWrite32(regs + 0x64, 0x100)                                                         // edu: clear the cause
    try Line.ack(line)
    mmioWrite32(regs + 0x60, 0x101)                                                         // and once more: the Line is armed again
    events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, try Line.info(line).count == 2 else { return 12 }
    // Cleared and raised again before the ack: the line is masked until then, so it comes after the ack and not before.
    mmioWrite32(regs + 0x64, 0x101)
    mmioWrite32(regs + 0x60, 0x104)
    guard try Line.info(line).count == 2 else { return 53 }
    try Line.ack(line)
    events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, try Line.info(line).count > 2, mmioRead32(regs + 0x24) & 0x104 == 0x104 else { return 54 }
    mmioWrite32(regs + 0x64, 0x104)
    try Line.ack(line)
    Log.write("athanor: hwprobe: edu's interrupt came as a Line event twice, with its time, and one raised before the ack came after it\n")
    // DMA: edu copies 64 bytes from a page of ours into its buffer and back into another page, through a Stream's device addresses, and says so with its interrupt.
    let stream = try Stream.make(lease, requester: edu.requester)
    let memory = try Memory.create(pages: 3, eager: true)
    let at = try Memory.map(memory, length: 12288, Prot.read | Prot.write)
    guard let list = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at + 8192)) else { return 13 }                // the third page holds the list
    let attached = try Stream.attach(stream, memory, length: 8192, addresses: list)
    let pages = (load64(at + 8192), load64(at + 8200))
    guard attached == 2 else { return 13 }
    var k: UInt64 = 0
#if arch(arm64)
    // edu masks DMA addresses to 28 bits, and arm64's RAM starts above that: only the attach and the page list can be checked here (virtio's DMA checks the rest).
    guard pages.0 != 0, pages.1 != 0, pages.0 != pages.1 else { return 17 }
    try Stream.detach(stream, memory, length: 8192)
    Log.write("athanor: hwprobe: a Stream attached and detached two pages and listed their device addresses\n")
    k = 0
#else
    while k < 64 { store8(at + k, k * 3 + 1); store8(at + 4096 + k, 0); k += 1 }
    mmioWrite64(regs + 0x80, pages.0); mmioWrite64(regs + 0x88, 0x40000); mmioWrite64(regs + 0x90, 64)
    mmioWrite64(regs + 0x98, 1 | 4)                                                          // RAM to the device, with an interrupt
    guard try dmaDone(set, line, regs) else { return 14 }
    mmioWrite64(regs + 0x80, 0x40000); mmioWrite64(regs + 0x88, pages.1); mmioWrite64(regs + 0x90, 64)
    mmioWrite64(regs + 0x98, 1 | 2 | 4)                                                      // the device to RAM, with an interrupt
    guard try dmaDone(set, line, regs) else { return 15 }
    k = 0
    while k < 64 { if load8(at + 4096 + k) != (k * 3 + 1) & 0xff { return 16 }; k += 1 }
    try Stream.detach(stream, memory, length: 8192)
    Log.write("athanor: hwprobe: edu moved 64 bytes through a Stream to its buffer and back\n")
#endif
    guard try contiguousMemory(stream) else { return 18 }
    do throws(Status) {
        guard try twoImages(stream) else { return 0x36 }
        Log.write("athanor: hwprobe: contiguous memory: two runs of 8100 pages held at once with one of 5 between, each whole and apart\n")
    } catch {
        guard error == .noMemory else { return 0x37 }
        Log.write("athanor: hwprobe: contiguous memory: the pool has no room for two runs of 8100 pages\n")
    }
    guard try uncachedMemory(stream) else { return 0x34 }
    do {
        guard let list = malloc(64) else { return 0x35 }
        defer { free(list) }
        let addresses = unsafe list.assumingMemoryBound(to: UInt64.self)
        let plain = try Memory.create(pages: 1), pool = try Memory.contiguous(pages: 1, stream: stream)
        try Stream.attach(stream, plain, length: 4096, addresses: addresses)
        try Stream.attach(stream, pool, length: 4096, addresses: addresses + 1)
        guard try unsafe reachChecked(lease, near: addresses[0], pool: pool, poolAt: addresses[1]) else { return 0x35 }
        try Stream.detach(stream, plain, length: 4096); try Stream.detach(stream, pool, length: 4096)
    }
    Log.write("athanor: hwprobe: a stream's reach: device addresses at its offset, memory made inside it, a page outside refused\n")
    Log.write("athanor: hwprobe: uncached memory: zeroed, kept what was written, attached, and refused as a call's buffer\n")
    Log.write("athanor: hwprobe: contiguous memory: 5 aligned pages in one zeroed run, refused what the pool has not, and the run made again once let go\n")
    // STEER: the wired line moved to the next core, where its interrupt is then taken. An event taken before the move (a level interrupt
    // delivered once more) is acknowledged and waited past: edu's cause stays raised, so the next delivery follows the new route.
    let cores = UInt64(max(Load.cores, 1))
    let wiredFrom = try Line.detail(line).core, wiredTo = (wiredFrom + 1) % cores
    var busyTries = 0
    while true {
        do throws(Status) { _ = try Line.steer(line, core: wiredTo); break } catch {
            guard error == .busy, busyTries < 1000 else { throw error }                     // in service at the I/O APIC: it ends with its EOI
            busyTries += 1
        }
    }
    try Line.ack(line)
    mmioWrite32(regs + 0x60, 0x100)
    var tookOnTarget = false, waits = 0
    while !tookOnTarget, waits < 4 {
        events = Events()
        try WaitSet.wait(set, into: &events)
        guard events.count == 1, events.cookie(0) == 0x11e8 else { return 38 }
        if mmioRead32(regs + 0x24) & 0x100 != 0, try Line.detail(line).core == wiredTo { tookOnTarget = true } else { try Line.ack(line) }
        waits += 1
    }
    guard tookOnTarget else { return 39 }
    mmioWrite32(regs + 0x64, 0x100)
    try Line.ack(line)
    Log.write("athanor: hwprobe: STEER moved edu's wired line from core " + String(wiredFrom) + " to core " + String(wiredTo) + ", where it was then taken\n")
    // A resizable Memory (zero-filled: resizable is not eager; 2 pages, up to 4) cannot shrink while a Stream holds any of its pages, nor be attached past its size.
    let grows = sys(Call.memCreate, 2, 4, 4, 0)
    guard grows.status == 0 else { return 23 }
    let growing = Handle(raw: grows.r1)
    guard (try? Stream.attach(stream, growing, length: 12288, addresses: list)) == nil else { return 24 }    // past its 2 pages
    guard try Stream.attach(stream, growing, length: 8192, addresses: list) == 2 else { return 25 }
    guard sys(Call.mem, 0, growing.raw, 1).status == 0x0a else { return 26 }                          // Busy: a page is attached
    try Stream.detach(stream, growing, length: 8192)
    guard sys(Call.mem, 0, growing.raw, 1).status == 0 else { return 27 }
    Log.write("athanor: hwprobe: a resizable Memory was not shrunk while a Stream held its pages, and was after\n")
    // A Trap: the firmware call it was minted for answers, any other is refused and never reaches the machine (a reset would end this run).
    let trap = sys(Call.lease, 12, lease.raw, 1)                                              // PROBE only
    guard trap.status == 0 else { return 23 }
    let probed = sys(Call.lease, 13, trap.r1, 0)
#if arch(arm64)
    guard probed.status == 0, probed.r1 >= 0x1_0000 else { return 24 }                       // the PSCI version: 1.0 or later
#else
    guard probed.status == 0, probed.r1 != 0 else { return 24 }                              // the ACPI RSDP
#endif
    guard sys(Call.lease, 13, trap.r1, 1).status == 0x02, sys(Call.lease, 13, trap.r1, 2).status == 0x02 else { return 25 }
    Log.write("athanor: hwprobe: a Trap asked firmware for its version and was refused a reset and an off\n")
    // A message line: edu's MSI, one vector the kernel steered to a core, where the interrupt is then taken.
    var msiAt: UInt64 = UInt64(mmioRead32(found + 0x34) & 0xfc)
    while msiAt != 0, mmioRead32(found + msiAt) & 0xff != 5 { msiAt = UInt64(mmioRead32(found + msiAt) >> 8 & 0xfc) }
    guard msiAt != 0 else { return 30 }
    func programMSI(_ v: Line.Vector) {
        let control = mmioRead32(found + msiAt) >> 16
        mmioWrite32(found + msiAt, (mmioRead32(found + msiAt) & 0xffff) | (control & ~0x71) << 16)            // off, one message
        mmioWrite32(found + msiAt + 4, UInt32(truncatingIfNeeded: v.address))
        if control & 0x80 != 0 {                                                                 // 64-bit: address high, then data
            mmioWrite32(found + msiAt + 8, UInt32(truncatingIfNeeded: v.address >> 32)); mmioWrite32(found + msiAt + 0xc, UInt32(truncatingIfNeeded: v.data))
        } else { mmioWrite32(found + msiAt + 8, UInt32(truncatingIfNeeded: v.data)) }
        mmioWrite32(found + msiAt, (mmioRead32(found + msiAt) & 0xffff) | ((control & ~0x70) | 1) << 16)       // on
    }
    var msi = try Line.message(lease, requester: edu.messageRequester, msix: false, count: 1)
    guard msi.vectors.count == 1 else { return 31 }
    programMSI(msi.vectors[0])
    mmioWrite32(found + 4, mmioRead32(found + 4) | 0x400)                                   // INTx off
    try WaitSet.watch(set, msi.line, mask: 1, cookie: 0x5151)
    var k2: UInt64 = 0
    while k2 < 2 {
        mmioWrite32(regs + 0x60, 0x200)                                                     // edu: raise; with MSI on, a message
        events = Events()
        try WaitSet.wait(set, into: &events)
        guard events.count == 1, events.cookie(0) == 0x5151, events.bits(0) == 1 else { return 32 }
        try Line.ack(msi.line)                                                              // a message is not held: taken back before the cause is cleared
        mmioWrite32(regs + 0x64, 0x200)
        k2 += 1
    }
    let placed = try Line.detail(msi.line)
    guard try Line.info(msi.line).count == 2, placed.message, placed.vectors == 1, placed.core == msi.vectors[0].core else { return 33 }
    Log.write("athanor: hwprobe: edu's MSI came twice as a message Line's event, on core " + String(placed.core) + ", where the kernel steered it\n")
    // STEER: the MSI moved to the next core; the device is given what the kernel answers (amd64: the new core's address and vector; arm64:
    // what it wrote already, the ITS moves the event), and the next message is taken there.
    let msiTo = (placed.core + 1) % cores
    programMSI(try Line.steer(msi.line, core: msiTo))
    mmioWrite32(regs + 0x60, 0x200)
    events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, events.cookie(0) == 0x5151, events.bits(0) == 1 else { return 40 }
    try Line.ack(msi.line)
    mmioWrite32(regs + 0x64, 0x200)
    guard try Line.info(msi.line).count == 3, try Line.detail(msi.line).core == msiTo else { return 41 }
    guard (try? Line.steer(msi.line, core: 255)) == nil, (try? Line.steer(msi.line, bit: 1, core: 0)) == nil else { return 42 }     // no such core, no such vector
    Log.write("athanor: hwprobe: STEER moved edu's MSI from core " + String(placed.core) + " to core " + String(msiTo) + ", where it was then taken\n")
    // A message vector is masked by its driver, in the device; the kernel never masks one. Masked, a raise reaches nothing; unmasked, the next
    // is taken: the line's count says how many arrived. edu's MSI has no per-vector masks, so the library turns MSI off as a whole and the raise
    // meanwhile is lost (a per-vector mask would hold it pending, sent at the unmask).
    let before = try Line.info(msi.line).count
    let held = try bus.maskVector(edu, masked: true)
    mmioWrite32(regs + 0x60, 0x200)                                                         // raised while masked
    guard mmioRead32(regs + 0x24) & 0x200 != 0 else { return 45 }                          // edu holds the cause
    if !held { mmioWrite32(regs + 0x64, 0x200) }                                            // lost: cleared, and raised again once unmasked
    try bus.maskVector(edu, masked: false)
    if !held { mmioWrite32(regs + 0x60, 0x200) }
    events = Events()
    try WaitSet.wait(set, into: &events)
    guard events.count == 1, events.cookie(0) == 0x5151, events.bits(0) == 1 else { return 46 }
    try Line.ack(msi.line)
    mmioWrite32(regs + 0x64, 0x200)
    guard try Line.info(msi.line).count == before + 1 else { return 47 }                    // the masked raise reached nothing
    Log.write("athanor: hwprobe: edu's MSI, masked in the device, raised nothing, and unmasked was taken once\n")
    // DESTROY: one line, window or stream ends without the lease, and the interrupt or requester can be bound again.
    try Lease.destroy(msi.line)
    guard (try? Line.info(msi.line)) == nil else { return 34 }
    msi = try Line.message(lease, requester: edu.messageRequester, msix: false, count: 1)              // the requester's vector again: not busy
    try Lease.destroy(msi.line)
    try Lease.destroy(line)
    let again = try Line.make(lease, number: number, level: level, activeLow: low)            // the wired number again: not busy
    let w = try Lease.window(lease, base: bar0, length: 4096)
    try Lease.destroy(w)
    guard (try? Windows.map(w, length: 4096)) == nil else { return 35 }
    let s2 = try Stream.make(lease, requester: edu.requester)
    try Lease.destroy(s2)
    guard (try? Stream.attach(s2, memory, length: 4096, addresses: list)) == nil else { return 36 }
    guard sys(Call.lease, 15, lease.raw).status == 0x03, sys(Call.lease, 15, set.raw).status == 0x03 else { return 37 }     // a lease or a set is not destroyed here
    Log.write("athanor: hwprobe: a line, a window and a stream were each destroyed alone, and the line's interrupt bound again\n")
    // A lease derived with one vector of the root's budget: its first line takes it, a second is refused, and severing the child gives it back.
    let rootHas = try Lease.state(lease).vectors
    let one = try Lease.derive(lease, vectors: 1)
    let bound = try Line.message(one, requester: edu.messageRequester, msix: false, count: 1)
    guard (try? Line.message(one, requester: edu.messageRequester, msix: false, count: 1)) == nil, try Lease.state(one).vectors == 0 else { return 48 }
    guard sys(Call.lease, 14, one.raw, edu.messageRequester, 0, 1, 0).status == 0x1a else { return 49 }                   // limit
    guard sys(Call.lease, 9, one.raw, 1).status == 0, (try? Line.info(bound.line)) == nil, try Lease.state(lease).vectors == rootHas else { return 50 }
    Log.write("athanor: hwprobe: a lease derived with one vector bound one line, was refused a second, and gave the vector back when it ended\n")
    guard try windowTypes(lease) else { return 0x33 }
    Log.write("athanor: hwprobe: a window took a memory type and was divided, another type over it was refused, and its parts ended with it\n")
    guard windowIsNoBuffer(regs) else { return 52 }
    Log.write("athanor: hwprobe: a call given a window's address as its buffer was refused, reading and writing, and a wait on it too\n")
    guard try destroyedWindowFaults(lease, bar0: bar0, id: id) else { return 43 }
    Log.write("athanor: hwprobe: a mapped window was destroyed, and a touch of its page then faulted to the fault endpoint\n")
    mmioWrite32(found + msiAt, mmioRead32(found + msiAt) & ~0x1_0000)                         // MSI off (it outlives a warm boot), INTx back on for the wired line
    mmioWrite32(found + 4, mmioRead32(found + 4) & ~0x400)
    // The lease's ordered end: END says busy (quiescing) and everything still works; DONE severs, and what the lease made is revoked.
    guard sys(Call.lease, 9, lease.raw, 0).status == 0x0a, sys(Call.lease, 11, lease.raw).r1 == 1, (try? Line.info(again)) != nil else { return 20 }
    guard sys(Call.lease, 10, lease.raw).status == 0, sys(Call.lease, 11, lease.raw).r1 == 2 else { return 21 }
    guard (try? Line.ack(again)) == nil, (try? Line.info(again)) == nil, (try? Stream.detach(stream, memory, length: 8192)) == nil else { return 22 }
    Log.write("athanor: hwprobe: the lease ended in order: quiescing, then severed, its line and stream revoked\n")
    Log.write("athanor: hwprobe: the firmware tables, PCI configuration and a device's registers through leased windows\n")
    return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do { _ = try Startup.run(at: startup); code = try run() } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
