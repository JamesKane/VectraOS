// SPDX-License-Identifier: BSD-3-Clause

// What Sys stands on in a program linked without the floor (system/sys/floor):
// userboot, the launcher and what kernel-athanor/tools/build-user.sh builds.
// A heap over vm_map and threads. `Startup.run` calls `floorInit` with the
// handles the parent sent (the program's own Domain and a SchedContext);
// the heap works before that from a static area. backend/floor gives Sys the
// same names over the floor.

nonisolated(unsafe) var floorDomain: UInt64 = 0
nonisolated(unsafe) var floorSched: UInt64 = 0

public func floorInit(domain: UInt64, sched: UInt64) { floorDomain = domain; floorSched = sched }

// MARK: the program

var ownDomain: UInt64 { floorDomain }
var ownSched: UInt64 { floorSched }
/// Set by `Startup.run`.
nonisolated(unsafe) var ownEpoch: UInt64 = 0
nonisolated(unsafe) var logLevel: UInt8 = Log.Severity.info

func endProgram(_ code: UInt64) -> Never {
    _ = sys(Call.domainKill, floorDomain, code)
    while true {}
}

/// Ends a program that failed: it has no standard error, so `line` goes to
/// the log.
func failProgram(_ why: String, _ line: String) -> Never {
    Log.write(line)
    endProgram(1)
}

extension Process {
    /// Sets its Domain and SchedContext, from the startup block (`Startup.run` does).
    public static func use(own: UInt64, sched: UInt64) { floorInit(domain: own, sched: sched) }
}

// MARK: the heap: power-of-two blocks with a 16-byte header (class, or 0xff and the base for an aligned block), free lists by class

nonisolated(unsafe) var heapLock: UInt32 = 0
nonisolated(unsafe) var heapFree: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                                    UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) =
    (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
nonisolated(unsafe) var chunkNext: UInt64 = 0
nonisolated(unsafe) var chunkEnd: UInt64 = 0

@_extern(c, "ath_boot_heap") public func ath_boot_heap() -> UInt64

public func freeListAddress(_ cls: Int) -> UInt64 { address(of: &heapFree) + UInt64(cls) * 8 }

public func growHeap(_ need: UInt64) -> Bool {
    if chunkEnd == 0 && floorDomain == 0 {                                           // the first chunk: the static area
        chunkNext = ath_boot_heap(); chunkEnd = chunkNext + 16384 * 8
        if need <= chunkEnd - chunkNext { return true }
    }
    if floorDomain == 0 { return false }
    let size = need + 4096 > (1 << 20) ? (need + 4096 + 4095) & ~4095 : 1 << 20
    let mem = sys(Call.memCreate, size >> 12, 0)
    if mem.status != 0 { return false }
    let map = sys(Call.vmMap, floorDomain, mem.r1, 0, size, 0, Prot.read | Prot.write)
    _ = sys(Call.capClose, mem.r1)
    if map.status != 0 { return false }
    chunkNext = map.r1; chunkEnd = map.r1 + size                                     // the old chunk's tail is left behind
    return true
}

public func classOf(_ total: UInt64) -> Int {
    var c = 5, s: UInt64 = 32
    while s < total { s <<= 1; c += 1 }
    return c
}

@_cdecl("malloc")
public func malloc(_ n: Int) -> UnsafeMutableRawPointer? {
    let total = UInt64(n) + 16
    let cls = classOf(total)
    if cls >= 32 { return nil }
    lock(address(of: &heapLock))
    defer { unlock(address(of: &heapLock)) }
    let list = freeListAddress(cls)
    let head = load64(list)
    var block: UInt64
    if head != 0 {
        block = head
        store64(list, load64(head + 8))
    } else {
        let size = UInt64(1) << UInt64(cls)
        if chunkNext + size > chunkEnd || chunkNext == 0 { if !growHeap(size) { return nil } }
        if chunkNext + size > chunkEnd { return nil }
        block = chunkNext
        chunkNext += size
    }
    store64(block, UInt64(cls))
    return UnsafeMutableRawPointer(bitPattern: UInt(block + 16))
}

@_cdecl("free")
public func free(_ p: UnsafeMutableRawPointer?) {
    guard let p else { return }
    var block = UInt64(UInt(bitPattern: p)) - 16
    if load64(block) == 0xff { block = load64(block + 8) }                              // an aligned block: its real start
    let cls = Int(load64(block))
    lock(address(of: &heapLock))
    let list = freeListAddress(cls)
    store64(block + 8, load64(list))
    store64(list, block)
    unlock(address(of: &heapLock))
}

@_cdecl("posix_memalign")
public func posix_memalign(_ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>, _ alignment: Int, _ size: Int) -> Int32 {
    if alignment <= 16 {
        guard let p = malloc(size) else { return 12 }
        unsafe out.pointee = p
        return 0
    }
    guard let base = malloc(size + alignment + 16) else { return 12 }
    let start = UInt64(UInt(bitPattern: base)) + 16
    let aligned = (start + UInt64(alignment) - 1) & ~(UInt64(alignment) - 1)
    store64(aligned - 16, 0xff); store64(aligned - 8, UInt64(UInt(bitPattern: base)) - 16)
    unsafe out.pointee = UnsafeMutableRawPointer(bitPattern: UInt(aligned))
    return 0
}

// MARK: threads

/// Starts `entry(arg)` on a new thread of this domain, with a stack of `pages` pages, under the SchedContext `sched` (0: the domain's
/// own); returns the thread handle, or 0.
public func startThread(_ entry: @convention(c) (UInt64) -> Void, _ arg: UInt64, pages: UInt64 = 8, sched: UInt64 = 0) -> UInt64 {
    guard let rec = malloc(32) else { return 0 }
    let r = UInt64(UInt(bitPattern: rec))
    store64(r, UInt64(unsafe unsafeBitCast(entry, to: UInt.self))); store64(r + 8, arg)
    let mem = sys(Call.memCreate, pages, 0)
    if mem.status != 0 { free(rec); return 0 }
    let map = sys(Call.vmMap, floorDomain, mem.r1, 0, pages << 12, 0, Prot.read | Prot.write)
    _ = sys(Call.capClose, mem.r1)
    if map.status != 0 { free(rec); return 0 }
    store64(r + 16, map.r1); store64(r + 24, pages << 12)
    let tramp = UInt64(unsafe unsafeBitCast(floorThreadEntry as @convention(c) (UInt64) -> Void, to: UInt.self))
    let t = sys(Call.threadCreate, floorDomain, sched == 0 ? floorSched : sched, tramp, map.r1 + (pages << 12), r, 0)
    if t.status != 0 || sys(Call.threadStart, t.r1).status != 0 {                     // no thread to take its stack and record with it
        if t.status == 0 { _ = sys(Call.capClose, t.r1) }
        _ = sys(Call.vmUnmap, floorDomain, map.r1, pages << 12)
        free(rec)
        return 0
    }
    return t.r1
}

@_cdecl("floor_thread_entry")
public func floorThreadEntry(_ rec: UInt64) {
    let fn = unsafe unsafeBitCast(UInt(load64(rec)), to: (@convention(c) (UInt64) -> Void).self)
    let arg = load64(rec + 8), stack = load64(rec + 16), length = load64(rec + 24)
    free(UnsafeMutableRawPointer(bitPattern: UInt(rec)))
    fn(arg)
    ath_thread_leave(floorDomain, stack, length)                         // the stack goes with the thread: a domain has room for 2048 mappings
    while true {}
}

