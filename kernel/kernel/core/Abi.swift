// [BM] The ABI's values (include/athanor/abi.h), as the core uses them. The header is the source; a host test reads it and
// compares every value here, so neither can drift (Q15).

enum Status: UInt32 {
    case ok = 0x00, badHandle = 0x01, noRights = 0x02, invalid = 0x03, wouldBlock = 0x04, noMemory = 0x05, unsupported = 0x06, busy = 0x0a, timedOut = 0x15
    case budgetExceeded = 0x07, revoked = 0x0e, canceled = 0x17, stale = 0x18, poisoned = 0x19, limit = 0x1a
}

enum Kind: UInt32 {
    case none = 0, domain, thread, schedContext, memory, endpoint, signal, waitSet, doorbell, window, line, stream, trap, lease, supply
    case part = 16, replyToken, badge, stop
}

struct Rights: Equatable {
    var bits: UInt32
    /// Rights only shrink (01 §1): `self` may be asked for `need` when it holds all of its bits.
    func contains(_ need: Rights) -> Bool { need.bits & ~bits == 0 }
    static let grant = Rights(bits: 1 << 0), destroy = Rights(bits: 1 << 1), inspect = Rights(bits: 1 << 2)
    static let debug = Rights(bits: 1 << 3), manage = Rights(bits: 1 << 4)
    static let invoke = Rights(bits: 1 << 8)
    static let common: UInt32 = 0xff
    // Memory's own (bit 8 up): what a mapping of it may allow. Execute is never minted by `mem_create` (04 §3).
    static let raise = Rights(bits: 1 << 8), waitFor = Rights(bits: 1 << 9), bind = Rights(bits: 1 << 8), start = Rights(bits: 1 << 8), call = Rights(bits: 1 << 8), reply = Rights(bits: 1 << 9)
    static let mapRead = Rights(bits: 1 << 8), mapWrite = Rights(bits: 1 << 9), mapExec = Rights(bits: 1 << 10), resize = Rights(bits: 1 << 11)
}

enum Call: UInt32 { case capClose = 1, capAttenuate, capCopy, capInfo, memCreate, vmMap, vmUnmap, vmProtect, schedCreate, threadCreate, threadStart, threadExit, threadInfo, addrWait, addrWake, ipcCall, ipcRecv, ipcReply, ipcReplyRecv, endpointCreate, badgeMint, signalCreate, signalRaise, signalWait, waitsetCreate, waitsetWatch, waitsetWait, domainCreate, domainKill, faultBind, domainInfo, logWrite, lease, mem, debug, sched, random
    case doorbell = 38 }

/// A handle: slot in bits 0 to 23, slot generation in 24 to 63. 0 is null; generations start at 1; all ones is retired.
struct Handle: Equatable {
    static let slotBits: UInt64 = 24, generationBits: UInt64 = 40
    static let null = Handle(raw: 0)
    var raw: UInt64
    init(raw: UInt64) { self.raw = raw }
    init(slot: UInt64, generation: UInt64) { raw = (generation << Handle.slotBits) | (slot & ((1 << Handle.slotBits) - 1)) }
    var slot: UInt64 { raw & ((1 << Handle.slotBits) - 1) }
    var generation: UInt64 { raw >> Handle.slotBits }
    static let maxGeneration: UInt64 = (1 << generationBits) - 1     // retired: never minted
}
