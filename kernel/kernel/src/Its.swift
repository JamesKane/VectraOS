// The GICv3 ITS (the GICv3/v4 architecture specification, IHI 0069, chapters 5 and 6): message interrupts on arm64. A device writes an
// EventID to GITS_TRANSLATER; the ITS turns (DeviceID, EventID) into an LPI through the device's interrupt translation table (ITT) and
// delivers it to a collection, one per core. The DeviceID is the one the IORT gives the PCI requester id (`MessageIds`, from the loader's
// reading of it), or the requester id itself on a machine with no IORT. EventIDs are the Lines' message keys less 1024, global, so an
// LPI (8192 + event) names one line whatever device sent it, and each device's ITT covers all 256 events.
//
// The boot core sets it up once for every core (`itsBoot`), before anything counts frames: the tables are the kernel's for its life (a
// redistributor's EnableLPIs need not clear once set, so its tables cannot safely be given back). Commands run under the Lines lock with
// interrupts masked, each batch ending in a SYNC whose completion is polled a bounded number of times; a queue that stalls or does not
// finish wedges the ITS, and message lines are refused from then on. The state frame: words 0-15 each core's RDbase (as MAPC and SYNC name
// it), 16-31 its redistributor frame, then device entries of three words from word 32: (device id + 1, ITT, events mapped).
import KernelC

let itsEvents: UInt64 = 256, itsFirstLpi: UInt64 = 8192
private let itsIdBits: UInt64 = 13                                // GICR_PROPBASER.IDbits: 14 bits, LPIs 8192 to 16383
private let itsMaxDevices: UInt64 = 160, itsDeviceFrom: UInt64 = 32
nonisolated(unsafe) private var itsBase: UInt64 = 0                // the ITS's registers; 0: no ITS, or not set up
nonisolated(unsafe) private var itsState: UInt64 = 0
nonisolated(unsafe) private var itsQueue: UInt64 = 0
nonisolated(unsafe) private var itsWriter: UInt64 = 0
nonisolated(unsafe) private var itsConfig: UInt64 = 0
nonisolated(unsafe) private var itsDeviceIds: UInt64 = 0           // the device ids the flat device table covers
nonisolated(unsafe) private var itsWedged = false

var itsReady: Bool { unsafe itsBase != 0 && !itsWedged }
var itsAddress: UInt64 { unsafe itsBase }

private func stateWord(_ w: UInt64) -> UInt64 { Crucible.readWord(unsafe itsState + w * 8) }
private func setStateWord(_ w: UInt64, _ v: UInt64) { Crucible.writeWord(unsafe itsState + w * 8, v) }

/// Polls `done` a bounded number of times; false if it never held.
private func itsSpin(_ done: () -> Bool) -> Bool {
    var n = 0
    while n < 10_000_000 { if done() { return true }; n += 1 }
    return false
}

/// The ITS at the loader's address (handoff word 45), its tables, the command queue, and every core's LPIs and collection. Says what it found.
func itsBoot() {
    guard hasLoader(), loaderWord(45) != 0 else { console { putsRaw("athanor: its: none (message interrupts off)\n") }; return }
    let base = loaderWord(45)
    func fail(_ why: StaticString) { console { putsRaw("athanor: its: "); putsRaw(why); putsRaw(" (message interrupts off)\n") } }
    arch_mmio_write32(base, 0)                                                             // GITS_CTLR: off, then quiescent
    guard itsSpin({ arch_mmio_read32(base) & 0x8000_0000 != 0 }) else { fail("not quiescent"); return }
    let typer = arch_mmio_read64(base + 8)
    let ittEntry = (typer >> 4 & 0xf) + 1, deviceBits = (typer >> 13 & 0x1f) + 1, eventBits = (typer >> 8 & 0x1f) + 1
    guard typer & 1 != 0, ittEntry * itsEvents <= 4096, eventBits >= 8 else { fail("no physical LPIs"); return }
    guard let state = FrameTable.alloc(), let config = FrameTable.allocRun(2), let queue = FrameTable.alloc() else { fail("no memory"); return }
    unsafe itsState = state; unsafe itsConfig = config; unsafe itsQueue = queue
    var b: UInt64 = 0
    while b < 2 * 4096 { Crucible.writeWord(config + b, 0x8080_8080_8080_8080); b += 8 }     // priority 0x80, each disabled
    Crucible.cleanToMemory(config, 2 * 4096)
    // Every core's redistributor: the shared configuration table, a pending table of its own (64 KiB aligned), EnableLPIs.
    let cacheable: UInt64 = 7 << 7 | 1 << 10                                                 // inner write-back, inner shareable
    var c: UInt64 = 0
    while c < coresOnline, c < 16 {
        guard let rd = redistributor(mpidrOf(c), index: c) else { fail("a core has no redistributor"); return }
        let rtyper = arch_mmio_read64(rd + 8)
        guard rtyper & 1 != 0, arch_mmio_read32(rd) & 1 == 0 else { fail("a redistributor has no LPIs, or has them on already"); return }
        guard let pending = FrameTable.allocRun(1, align: 16) else { fail("no memory"); return }
        Crucible.cleanToMemory(pending, 4096)
        arch_mmio_write64(rd + 0x70, config | cacheable | itsIdBits)                       // GICR_PROPBASER
        arch_mmio_write64(rd + 0x78, pending | cacheable | 1 << 62)                        // GICR_PENDBASER, PTZ: it is zero
        arch_mmio_write32(rd, arch_mmio_read32(rd) | 1)                                     // EnableLPIs
        setStateWord(c, typer >> 19 & 1 != 0 ? rd >> 16 : rtyper >> 8 & 0xffff)            // PTA: the frame's address, else the processor number
        setStateWord(16 + c, rd)
        c += 1
    }
    // The device and collection tables: flat, in 64 KiB pages. The collection table takes one; the device table enough for every device id
    // the ITS has below 65536 (the PCI requester ids a segment has: the Sky1's IORT maps its buses 48 to 255 one to one), at most 16.
    var n: UInt64 = 0
    while n < 8 {
        let at = base + 0x100 + n * 8, v = arch_mmio_read64(at), type = v >> 56 & 7
        n += 1
        guard type == 1 || type == 4 else { continue }
        let entry = (v >> 48 & 0x1f) + 1
        let ids: UInt64 = 1 << min(deviceBits, 16)
        let pages = type == 1 ? min(max((ids * entry + 0xffff) >> 16, 1), 16) : 1
        guard let table = FrameTable.allocRun(16 * pages, align: 16) else { fail("no memory"); return }
        Crucible.cleanToMemory(table, 16 * 4096 * pages)
        arch_mmio_write64(at, 1 << 63 | 7 << 59 | type << 56 | (entry - 1) << 48 | table | 1 << 10 | 2 << 8 | (pages - 1))
        guard arch_mmio_read64(at) >> 8 & 3 == 2 else { fail("a table refused 64 KiB pages"); return }
        if type == 1 { unsafe itsDeviceIds = min((pages << 16) / entry, ids) }
    }
    guard unsafe itsDeviceIds != 0 else { fail("no device table"); return }
    arch_mmio_write64(base + 0x80, 1 << 63 | 7 << 59 | queue | 1 << 10)                    // GITS_CBASER: one 4 KiB page
    arch_mmio_write64(base + 0x88, 0)
    unsafe itsWriter = 0
    arch_mmio_write32(base, 1)                                                              // Enabled
    unsafe itsBase = base
    c = 0
    while c < coresOnline, c < 16 {
        guard itsCommand(0x09, 0, 1 << 63 | stateWord(c) << 16 | c) else { fail("MAPC failed"); unsafe itsBase = 0; return }    // MAPC: collection c is core c
        c += 1
    }
    guard itsSync(0) else { fail("SYNC failed"); unsafe itsBase = 0; return }
    console {
        putsRaw("athanor: its at "); putHexRaw(base); putsRaw(": a collection for each of "); putDecRaw(min(coresOnline, 16))
        putsRaw(" cores, device ids below "); putDecRaw(unsafe itsDeviceIds); putsRaw(", events "); putDecRaw(itsEvents); putsRaw("\n")
    }
    console {
        if MessageIds.fromIort { putsRaw("athanor: its: deviceid via IORT, "); putDecRaw(MessageIds.entries); putsRaw(" root complex mappings\n") }
        else { putsRaw("athanor: its: deviceid is the requester id (no IORT root complex)\n") }
    }
}

/// One command into the queue (the queue drains after each batch, so it is never full).
private func itsCommand(_ d0: UInt64, _ d1: UInt64, _ d2: UInt64) -> Bool {
    guard unsafe itsBase != 0, !(unsafe itsWedged) else { return false }
    let at = unsafe itsQueue + itsWriter
    Crucible.writeWord(at, d0); Crucible.writeWord(at + 8, d1); Crucible.writeWord(at + 16, d2); Crucible.writeWord(at + 24, 0)
    Crucible.cleanToMemory(at, 32)
    unsafe itsWriter = (itsWriter + 32) % 4096
    arch_mmio_write64(unsafe itsBase + 0x88, unsafe itsWriter)                              // GITS_CWRITER
    return true
}

/// A SYNC to `core`'s redistributor, then the queue read to the end. A stall (CREADR bit 0) or no end wedges the ITS.
private func itsSync(_ core: UInt64) -> Bool {
    guard itsCommand(0x05, 0, stateWord(core) << 16) else { return false }
    var n = 0, r: UInt64 = 0
    while n < 10_000_000 {
        r = arch_mmio_read64(unsafe itsBase + 0x90)                                         // GITS_CREADR
        if unsafe r & 1 != 0 || r & 0xfffe0 == itsWriter { break }
        n += 1
    }
    if unsafe r & 1 != 0 || r & 0xfffe0 != itsWriter {
        unsafe itsWedged = true
        console { putsRaw("athanor: its: the command queue stalled; message interrupts off\n") }
        return false
    }
    return true
}

private func itsDevice(_ id: UInt64) -> UInt64? {
    var i: UInt64 = 0
    while i < itsMaxDevices { if stateWord(itsDeviceFrom + i * 3) == id + 1 { return i }; i += 1 }
    return nil
}

private func itsSetConfig(_ event: UInt64, enabled: Bool) {
    let at = unsafe itsConfig + (event & ~7), shift = (event & 7) * 8
    Crucible.writeWord(at, Crucible.readWord(at) & ~(0xff << shift) | (enabled ? 0x81 : 0x80) << shift)
    Crucible.cleanToMemory(at, 8)
}

/// Event `key - 1024` of ITS DeviceID `device` (`MessageIds`) to core `core`'s collection, its LPI enabled (MAPD the first time, MAPTI, INV, SYNC). The Lines lock is held.
func itsMap(deviceId device: UInt64, key: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
    guard itsReady else { return (.unsupported, 0, 0) }
    guard key >= 1024, key < 1024 + itsEvents, core >= 0, UInt64(core) < min(coresOnline, 16), unsafe device < itsDeviceIds else { return (.unsupported, 0, 0) }
    let event = key - 1024
    var d = itsDevice(device)
    if d == nil {
        var i: UInt64 = 0
        while i < itsMaxDevices, stateWord(itsDeviceFrom + i * 3) != 0 { i += 1 }
        guard i < itsMaxDevices else { return (.limit, 0, 0) }
        guard let itt = FrameTable.alloc() else { return (.noMemory, 0, 0) }
        Crucible.cleanToMemory(itt, 4096)
        guard itsCommand(0x08 | device << 32, 7, 1 << 63 | itt), itsSync(UInt64(core)) else { FrameTable.free(itt); return (.unsupported, 0, 0) }   // MAPD: 8 event bits
        setStateWord(itsDeviceFrom + i * 3, device + 1); setStateWord(itsDeviceFrom + i * 3 + 1, itt); setStateWord(itsDeviceFrom + i * 3 + 2, 0)
        d = i
    }
    guard let dev = d else { return (.unsupported, 0, 0) }
    itsSetConfig(event, enabled: true)
    guard itsCommand(0x0a | device << 32, event | (itsFirstLpi + event) << 32, UInt64(core)),       // MAPTI
          itsCommand(0x0c | device << 32, event, 0),                                              // INV
          itsSync(UInt64(core)) else { itsSetConfig(event, enabled: false); return (.unsupported, 0, 0) }
    setStateWord(itsDeviceFrom + dev * 3 + 2, stateWord(itsDeviceFrom + dev * 3 + 2) + 1)
    return (.ok, unsafe itsBase + 0x1_0040, event)                                          // GITS_TRANSLATER
}

/// Moves event `key - 1024` of ITS DeviceID `device` from core `from`'s collection to `core`'s (MOVI), then a SYNC to each redistributor, the
/// old one first: the move is done and nothing of the event is left behind there. The LPI and what the device writes stay. The Lines lock is held.
func itsMove(deviceId device: UInt64, key: UInt64, from: Int, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
    guard itsReady else { return (.unsupported, 0, 0) }
    let cores = min(coresOnline, 16)
    guard key >= 1024, key < 1024 + itsEvents, core >= 0, UInt64(core) < cores, from >= 0, UInt64(from) < cores else { return (.invalid, 0, 0) }
    guard itsDevice(device) != nil else { return (.invalid, 0, 0) }
    let event = key - 1024
    guard itsCommand(0x01 | device << 32, event, UInt64(core)),                                   // MOVI
          itsSync(UInt64(from)), itsSync(UInt64(core)) else { return (.unsupported, 0, 0) }
    return (.ok, unsafe itsBase + 0x1_0040, event)
}

/// Undoes `itsMap`: the LPI off, the event discarded; the device's last event gone, the device unmapped and its ITT given back. The Lines lock is held.
func itsUnmap(deviceId device: UInt64, key: UInt64) {
    guard unsafe itsBase != 0, key >= 1024, key < 1024 + itsEvents, let dev = itsDevice(device) else { return }
    let event = key - 1024
    itsSetConfig(event, enabled: false)
    _ = itsCommand(0x0f | device << 32, event, 0)                                       // DISCARD
    _ = itsSync(0)
    let left = stateWord(itsDeviceFrom + dev * 3 + 2) &- 1
    setStateWord(itsDeviceFrom + dev * 3 + 2, left)
    guard left == 0 else { return }
    let itt = stateWord(itsDeviceFrom + dev * 3 + 1)
    let unmapped = itsCommand(0x08 | device << 32, 0, 0) && itsSync(0)                    // MAPD, not valid
    setStateWord(itsDeviceFrom + dev * 3, 0); setStateWord(itsDeviceFrom + dev * 3 + 1, 0)
    if unmapped { FrameTable.free(itt) }                                                    // an ITS that refused may still read it: kept
}

/// The ITS off (quiescent) and every redistributor's LPIs off, so nothing writes the tables once the next kernel owns the memory (warm boot).
func itsOff() {
    guard unsafe itsBase != 0 else { return }
    arch_mmio_write32(unsafe itsBase, 0)
    _ = itsSpin { arch_mmio_read32(unsafe itsBase) & 0x8000_0000 != 0 }
    var c: UInt64 = 0
    while c < 16 {
        let rd = stateWord(16 + c)
        if rd != 0 {
            arch_mmio_write32(rd, arch_mmio_read32(rd) & ~1)
            _ = itsSpin { arch_mmio_read32(rd) & 1 << 3 == 0 }                                // RWP
        }
        c += 1
    }
}
