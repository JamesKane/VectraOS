// [BM] The development host's Crucible (K.5: the core runs unmodified on a host). Memory is a set of 4 KiB pages a test fills,
// each backed by real memory so the atomics of lib/object can run on it; a read of a page nobody wrote counts as stray and reads
// 0, so a test can say the core read nothing it should not. (Host only: the kernel image has no Dictionary.)
import Synchronization

enum Crucible: CrucibleSurface, CrucibleTranslation, CrucibleCpu, CrucibleContext {
    static var ramBase: UInt64 { 0x4000_0000 }
    static var relativeRelocation: UInt64 { 1027 }

    nonisolated(unsafe) static var pages: [UInt64: UnsafeMutableRawPointer] = unsafe [:]
    nonisolated(unsafe) static var strayReads = 0
    /// Words read: what a test holds a bound on work against.
    nonisolated(unsafe) static var reads = 0
    /// Address ranges a test says the machine cannot map (inclusive start, exclusive end), and the ranges it was asked to map.
    nonisolated(unsafe) static var unmappable: [(UInt64, UInt64)] = []
    nonisolated(unsafe) static var mapped: [(UInt64, UInt64)] = []

    static func reset() {
        let all = unsafe Array(pages.values)
        var i = 0
        while unsafe i < all.count { unsafe all[i].deallocate(); i += 1 }
        unsafe pages = [:]; unsafe strayReads = 0; unsafe unmappable = []; unsafe mapped = []
        unsafe spaces = [:]; unsafe tableFrames = [:]; unsafe regions = [:]
    }

    /// Held while `pages` is looked at or added to: a test's two cores are two threads. The page itself is theirs to race on, as memory is.
    private static let pagesLock = Mutex(())

    private static func page(_ address: UInt64, create: Bool) -> UnsafeMutableRawPointer? {
        let key = address & ~4095
        unsafe pagesLock._unsafeLock()
        defer { unsafe pagesLock._unsafeUnlock() }
        if let p = unsafe pages[key] { return unsafe p }
        guard create else { return nil }
        let p = unsafe UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        unsafe p.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        unsafe pages[key] = p
        return unsafe p
    }

    static func pointer(_ address: UInt64) -> UnsafeMutableRawPointer {
        unsafe page(address, create: true)! + Int(address & 4095)
    }
    static func write(_ address: UInt64, _ value: UInt64) { unsafe pointer(address).storeBytes(of: value, as: UInt64.self) }
    static func writeWord(_ address: UInt64, _ value: UInt64) { precondition(address & 7 == 0); write(address, value) }
    static func zeroPage(_ address: UInt64) {
        unsafe page(address, create: true)!.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
    }

    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> Bool {
        for (a, b) in unsafe unmappable where base < b && base + size > a { return false }
        unsafe mapped.append((base, base + size))
        return true
    }
    nonisolated(unsafe) static var translationDrops = 0
    static func dropTranslations() { unsafe translationDrops += 1 }

    static func readWord(_ address: UInt64) -> UInt64 {
        unsafe reads += 1
        guard address & 7 == 0, let p = unsafe page(address, create: false) else { unsafe strayReads += 1; return 0 }
        return unsafe (p + Int(address & 4095)).load(as: UInt64.self)
    }
}

// MARK: translation: a software page table, so the core's address-space code runs on the host.
extension Crucible {
    static var userBase: UInt64 { 0x1_0000 }
    static var userLimit: UInt64 { 1 << 47 }

    /// root -> (page -> (physical address, access bits)), the table frames each root holds, and the 2 MiB regions that cost one.
    nonisolated(unsafe) static var spaces: [UInt64: [UInt64: (UInt64, UInt8)]] = [:]
    nonisolated(unsafe) static var tableFrames: [UInt64: [UInt64]] = [:]
    nonisolated(unsafe) static var regions: [UInt64: Set<UInt64>] = [:]

    /// The three dictionaries above, and the kicks, change shape as they are used, which the machine's tables do not: one lock for them, so that two host threads
    /// can stand for two cores (tests/Cores.swift). It guards the dictionaries only; what the core's own locks must guard is still theirs.
    nonisolated(unsafe) private static let gate: UnsafeMutableRawPointer = {
        let p = UnsafeMutableRawPointer.allocate(byteCount: 8, alignment: 8)
        unsafe p.storeBytes(of: 0, as: UInt64.self)
        return unsafe p
    }()
    private static func gated<R>(_ body: () -> R) -> R {
        while unsafe NativeWorld.exchange(gate, 1, .acquire) != 0 {}
        defer { unsafe NativeWorld.store(gate, 0, .release) }
        return body()
    }

    static func newRoot(tableFrame: () -> UInt64?) -> UInt64? { gated {
        guard let root = tableFrame() else { return nil }
        unsafe spaces[root] = [:]; unsafe tableFrames[root] = [root]; unsafe regions[root] = []
        return root
    } }

    static func map(_ root: UInt64, _ va: UInt64, _ pa: UInt64, _ access: Access, tableFrame: () -> UInt64?) -> Bool { gated {
        guard unsafe spaces[root] != nil, va & 4095 == 0, va < userLimit, unsafe spaces[root]![va] == nil else { return false }
        let region = va >> 21
        if unsafe !(regions[root]!.contains(region)) {                     // the first page of a 2 MiB region costs a table frame
            guard let t = tableFrame() else { return false }
            unsafe tableFrames[root]!.append(t); unsafe regions[root]!.insert(region)
        }
        fetchable(pa, access)
        unsafe spaces[root]![va] = (pa, access.bits)
        return true
    } }

    /// What a test makes happen while a page is being unmapped (on the machine: what another core does while this one is in the middle of an unmap). Runs once.
    nonisolated(unsafe) static var duringUnmap: (() -> Void)? = nil
    static func unmap(_ root: UInt64, _ va: UInt64) -> UInt64? {
        if let f = unsafe duringUnmap { unsafe duringUnmap = nil; f() }
        return gated {
            guard let e = unsafe spaces[root]?[va] else { return nil }
            unsafe spaces[root]![va] = nil
            return e.0
        }
    }

    /// How often the cores were made to drop what they hold, and what a test looks at as they are.
    nonisolated(unsafe) static var settles = 0
    nonisolated(unsafe) static var atSettle: (() -> Void)? = nil
    static func settle() { gated { unsafe settles += 1 }; if let f = unsafe atSettle { f() } }

    static func protect(_ root: UInt64, _ va: UInt64, _ access: Access) -> Bool { gated {
        guard let e = unsafe spaces[root]?[va] else { return false }
        fetchable(e.0, access)
        unsafe spaces[root]![va] = (e.0, access.bits)
        return true
    } }

    /// How often a range walk looked, for the checks that it does not look at every page of a range.
    nonisolated(unsafe) static var looks = 0
    static func hole(_ root: UInt64, _ va: UInt64) -> UInt64 { gated {
        unsafe looks += 1
        if unsafe spaces[root]?[va & ~4095] != nil { return 0 }
        guard let present = unsafe regions[root] else { return 4096 }
        if !present.contains(va >> 21) { return present.contains { $0 >> 9 == va >> 30 } ? 1 << 21 : 1 << 30 }
        return 4096
    } }

    static func translate(_ root: UInt64, _ va: UInt64) -> (pa: UInt64, access: Access)? { gated {
        guard let e = unsafe spaces[root]?[va & ~4095] else { return nil }
        return (e.0 + (va & 4095), Access(bits: e.1))
    } }

    static func destroyRoot(_ root: UInt64, release: (UInt64) -> Void) { gated {
        for c in 0..<coreCount where unsafe activeRoots[c] == root { unsafe rootsFreedInUse += 1 }
        for f in unsafe tableFrames[root] ?? [] { release(f) }
        unsafe spaces[root] = nil; unsafe tableFrames[root] = nil; unsafe regions[root] = nil
    } }
}

// MARK: cores and context: virtual cores a test moves between, and a frame that is plain memory.
extension Crucible {
    static var coreCount: Int { 4 }
    nonisolated(unsafe) static var hostCore = 0
    nonisolated(unsafe) static var kicks: [Int] = []
    static var currentCore: Int { unsafe hostCore }
    nonisolated(unsafe) static var slowCores: Set<Int> = []
    static var isSlowCore: Bool { unsafe slowCores.contains(hostCore) }
    /// What a test makes happen at the next kick (on the machine: what another core does meanwhile). Runs once.
    nonisolated(unsafe) static var duringKick: (() -> Void)? = nil
    static func kick(_ core: Int) {
        gated { unsafe kicks.append(core) }                    // two host threads may kick at once
        if let f = unsafe duringKick { unsafe duringKick = nil; f() }
    }
    nonisolated(unsafe) static var clock: UInt64 = 1_000        // the host's time: a test moves it
    nonisolated(unsafe) static var timerAt: UInt64 = 0         // what the timer is set to (0: stopped)
    static func nanoseconds() -> UInt64 { unsafe clock }
    static func counter() -> UInt64 { unsafe clock }
    static func armTimer(atNanoseconds at: UInt64) { unsafe timerAt = at }
    static func stopTimer() { unsafe timerAt = 0 }
    // Interrupts as arm64's: a wired line's key is its number; message keys 1024 + an event, the same on every core. With `perCoreKeys`, as
    // amd64's: every line a key of its core's, core * 256 + a vector from 64 to 239.
    nonisolated(unsafe) static var perCoreKeys = false
    static var wiredKeyIsNumber: Bool { !(unsafe perCoreKeys) }
    static func vectorKeys(core: Int) -> (from: UInt64, to: UInt64) {
        guard unsafe perCoreKeys else { return (1024, 1024 + 256) }
        return (UInt64(core) * 256 + 64, UInt64(core) * 256 + 240)
    }
    static func lineConfigure(_ number: UInt64, key: UInt64, core: Int, level: Bool, activeLow: Bool) -> Bool { number < 1024 }
    /// Each masking and unmasking of a wired line.
    nonisolated(unsafe) static var lineMasks: [(number: UInt64, masked: Bool)] = []
    static func lineMask(_ number: UInt64, key: UInt64, masked: Bool) { unsafe lineMasks.append((number, masked)) }
    nonisolated(unsafe) static var messages = true
    nonisolated(unsafe) static var released: [UInt64] = []
    static var messageReady: Bool { unsafe messages }
    static func messageProgram(requester: UInt64, key: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard requester < 1 << 13 else { return (.unsupported, 0, 0) }
        return unsafe perCoreKeys ? (.ok, 0xfee0_0000 | UInt64(core) << 12, key & 0xff) : (.ok, 0x0808_0000 + 0x1_0040, key - 1024)
    }
    static func messageRelease(requester: UInt64, key: UInt64) { unsafe released.append(key) }
    /// Each move asked of the controller: the number, the old key, the new key, the core. `moveBusy` answers `busy`, as a level interrupt in service.
    nonisolated(unsafe) static var moves: [(number: UInt64, key: UInt64, to: UInt64, core: Int)] = []
    nonisolated(unsafe) static var moveBusy = false
    static func lineMove(_ number: UInt64, message: Bool, key: UInt64, to newKey: UInt64, from: Int, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard core >= 0, core < coreCount else { return (.invalid, 0, 0) }
        guard !(unsafe moveBusy) || message else { return (.busy, 0, 0) }
        unsafe moves.append((number, key, newKey, core))
        guard message else { return (.ok, 0, 0) }
        return unsafe perCoreKeys ? (.ok, 0xfee0_0000 | UInt64(core) << 12, newKey & 0xff) : (.ok, 0x0808_0000 + 0x1_0040, newKey - 1024)
    }
    /// How often a lock may be found taken before the test is stopped: a core that waits for a lock it holds itself never gets it. 0: no limit.
    nonisolated(unsafe) static var relaxLimit = 0
    static func relax() {
        guard unsafe relaxLimit > 0 else { return }
        unsafe relaxLimit -= 1
        if unsafe relaxLimit == 0 { fatalError("a lock nobody will give up") }
    }
    /// The pages cleaned and not yet synced, those synced since a test last emptied the set, how often one was made executable without being in
    /// it, and the syncs: of one page, and of all.
    nonisolated(unsafe) static var cleaned: Set<UInt64> = []
    nonisolated(unsafe) static var synced: Set<UInt64> = []
    nonisolated(unsafe) static var unsynced = 0
    nonisolated(unsafe) static var syncs = (one: 0, all: 0)
    nonisolated(unsafe) static var dropped: [UInt64] = []
    static func dropCached(_ physical: UInt64) { gated { unsafe dropped.append(physical & ~4095) } }
    static func cleanCode(_ physical: UInt64) { gated { _ = unsafe cleaned.insert(physical & ~4095) } }
    static func syncCode(only: UInt64) {
        gated {
            if only == 0 { unsafe synced.formUnion(cleaned); unsafe cleaned = []; unsafe syncs.all += 1 }
            else { if let p = unsafe cleaned.remove(only & ~4095) { unsafe synced.insert(p) }; unsafe syncs.one += 1 }
        }
    }
    private static func fetchable(_ pa: UInt64, _ access: Access) { if access.canExec, unsafe !synced.contains(pa) { unsafe unsynced += 1 } }
    static var counterHz: UInt64 { 1_000_000_000 }
    static var counterKind: UInt64 { 1 }
    // The random source: the generator's 64 bytes at a page no test uses, and a hardware source a test turns on (`hostRandomKind`), xorshift.
    static var randomState: UInt64 { 0x3000 }
    nonisolated(unsafe) static var hostRandomKind: UInt64 = 0
    nonisolated(unsafe) static var hostRandomWord: UInt64 = 0x9e37_79b9
    static var hardwareRandomKind: UInt64 { unsafe hostRandomKind }
    static func hardwareRandom() -> UInt64? {
        guard unsafe hostRandomKind != 0 else { return nil }
        var x = unsafe hostRandomWord; x ^= x << 13; x ^= x >> 7; x ^= x << 17; unsafe hostRandomWord = x
        return x
    }
    nonisolated(unsafe) static var threadPointer: UInt64 = 0
    static func setThreadPointer(_ value: UInt64) { unsafe threadPointer = value }

    static var fpWords: Int { 66 }
    static func saveFP(_ area: UInt64) {}
    static func restoreFP(_ area: UInt64) {}
    static func initFP(_ area: UInt64) {}
    static var frameWords: Int { 34 }
    static func initFrame(_ frame: UInt64, entry: UInt64, sp: UInt64, arg: UInt64) {
        var i: UInt64 = 0
        while i < 34 { writeWord(frame + i * 8, 0); i += 1 }
        writeWord(frame, arg); writeWord(frame + 31 * 8, sp); writeWord(frame + 32 * 8, entry)
    }
    static func confineToUser(_ frame: UInt64) {}
    /// What a test makes happen as the kernel writes a call's first result: what another core does while a delivery or a reply has the thread in hand. Runs once.
    nonisolated(unsafe) static var duringResult: (() -> Void)? = nil
    static func setResult(_ frame: UInt64, _ index: Int, _ value: UInt64) {
        if let f = unsafe duringResult { unsafe duringResult = nil; f() }
        writeWord(frame + UInt64(index) * 8, value)
    }
    static func result(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + UInt64(index) * 8) }
    static func callNumber(_ frame: UInt64) -> UInt64 { readWord(frame + 8 * 8) }
    static func argument(_ frame: UInt64, _ index: Int) -> UInt64 { readWord(frame + UInt64(index) * 8) }
    static func programCounter(_ frame: UInt64) -> UInt64 { readWord(frame + 32 * 8) }
    static func setProgramCounter(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 32 * 8, value) }
    static func stackPointer(_ frame: UInt64) -> UInt64 { readWord(frame + 31 * 8) }
    static func setStackPointer(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 31 * 8, value) }
    static func setFirstArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame, value) }
    static func setSecondArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 8, value) }
    /// The firmware calls the host saw, the last first: tests read what a Trap asked for.
    nonisolated(unsafe) static var firmwareCalls: [UInt64] = []
    static func firmware(_ fn: UInt64, _ a1: UInt64, _ a2: UInt64) -> (status: Status, value: UInt64) {
        unsafe firmwareCalls.append(fn)
        return fn == 0 ? (.ok, 0x1_0001) : (fn <= 2 ? (.ok, 0) : (.invalid, 0))
    }
    static func setThirdArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 16, value) }
    static func setFourthArgument(_ frame: UInt64, _ value: UInt64) { writeWord(frame + 24, value) }
    static func restartCall(_ frame: UInt64) { writeWord(frame + 32 * 8, readWord(frame + 32 * 8) &- 4) }
    static func cleanToMemory(_ address: UInt64, _ length: UInt64) {}
    static func activateBoot() { unsafe activeRoots[hostCore] = 0 }
    nonisolated(unsafe) static var consoleOutput: [UInt8] = []
    static func consoleWrite(_ a: UInt64, _ count: UInt64) {
        var i: UInt64 = 0
        while i < count { unsafe consoleOutput.append(UInt8(truncatingIfNeeded: readWord((a + i) & ~7) >> (((a + i) & 7) * 8))); i += 1 }
    }
}
extension Crucible {
    /// The root each core translates through (0: the boot table), and how many cores were on a root when it was freed. On the machine such a
    /// core has lost the kernel's own mapping with the user's, so the count must stay 0.
    nonisolated(unsafe) static let activeRoots: UnsafeMutablePointer<UInt64> = {
        let p = UnsafeMutablePointer<UInt64>.allocate(capacity: coreCount); unsafe p.initialize(repeating: 0, count: coreCount); return unsafe p
    }()
    nonisolated(unsafe) static var rootsFreedInUse = 0
    static var activeRoot: UInt64 { unsafe activeRoots[hostCore] }
    static func activate(_ root: UInt64) { unsafe activeRoots[hostCore] = root }
}

// MARK: I/O ports (core/IoPorts.swift): the host keeps what the core asked of a machine with ports, for the tests.
extension Crucible {
    static var hasPorts: Bool { true }
    static var consolePort: UInt64 { 0x3f8 }
    nonisolated(unsafe) static var portsLoaded: UInt64 = 0
    nonisolated(unsafe) static var portsChanges = 0
    static func loadPorts(_ slot: UInt64) { unsafe portsLoaded = slot }
    static func portsChanged() { unsafe portsChanges += 1 }
}
