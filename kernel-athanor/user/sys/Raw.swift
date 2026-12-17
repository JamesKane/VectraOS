// [BM] The user side of the Athanor ABI (kernel/include/athanor/abi.h): `sys`, one typed wrapper over the assembly `ath_call`, the call
// numbers, and the few helpers every program uses. Each program is this file and its own Main.swift.

@_extern(c, "ath_call") public func ath_call(_ block: UnsafeMutablePointer<UInt64>)
@_extern(c, "ath_thread_word") public func ath_thread_word() -> UInt64
@_extern(c, "ath_touch") public func ath_touch(_ address: UInt64)

/// A call's status and four results.
public struct Reply { public var status: UInt64; public var r1: UInt64; public var r2: UInt64; public var r3: UInt64; public var r4: UInt64 }

public enum Call {
    public static let capClose: UInt64 = 1, capAttenuate: UInt64 = 2, capCopy: UInt64 = 3, capInfo: UInt64 = 4
    public static let memCreate: UInt64 = 5, vmMap: UInt64 = 6, vmUnmap: UInt64 = 7, vmProtect: UInt64 = 8
    public static let schedCreate: UInt64 = 9, threadCreate: UInt64 = 10, threadStart: UInt64 = 11, threadExit: UInt64 = 12, threadInfo: UInt64 = 13
    public static let addrWait: UInt64 = 14, addrWake: UInt64 = 15, ipcCall: UInt64 = 16, ipcRecv: UInt64 = 17, ipcReply: UInt64 = 18, ipcReplyRecv: UInt64 = 19
    public static let endpointCreate: UInt64 = 20, badgeMint: UInt64 = 21, domainCreate: UInt64 = 28, domainKill: UInt64 = 29, faultBind: UInt64 = 30
    public static let domainInfo: UInt64 = 31, logWrite: UInt64 = 32
    public static let signalCreate: UInt64 = 22, signalRaise: UInt64 = 23, signalWait: UInt64 = 24, waitsetCreate: UInt64 = 25, waitsetWatch: UInt64 = 26, waitsetWait: UInt64 = 27
}

public enum Prot { public static let read: UInt64 = 1, write: UInt64 = 2, exec: UInt64 = 4 }

/// The support page (abi.h): the ABI version, the cores, the counter's rate.
public let supportPage: UInt64 = 0x7f_ffff_e000

@inline(never)
public func sys(_ number: UInt64, _ a0: UInt64 = 0, _ a1: UInt64 = 0, _ a2: UInt64 = 0, _ a3: UInt64 = 0, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> Reply {
    var block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (number, a0, a1, a2, a3, a4, a5, 0)
    withUnsafeMutablePointer(to: &block) { p in
        p.withMemoryRebound(to: UInt64.self, capacity: 8) { ath_call($0) }
    }
    return Reply(status: block.0, r1: block.1, r2: block.2, r3: block.3, r4: block.4)
}

public func log(_ text: StaticString) { _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe text.utf8Start)), UInt64(text.utf8CodeUnitCount)) }

/// The address of a global the kernel reads or writes: globals, so the compiler assumes any call may change them.
public func address<T>(of value: inout T) -> UInt64 { withUnsafeMutablePointer(to: &value) { UInt64(UInt(bitPattern: $0)) } }

public func load64(_ address: UInt64) -> UInt64 { unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee }
public func load8(_ address: UInt64) -> UInt64 { UInt64(unsafe UnsafePointer<UInt8>(bitPattern: UInt(address))!.pointee) }
public func store8(_ address: UInt64, _ value: UInt64) { unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!.pointee = UInt8(truncatingIfNeeded: value) }
public func store64(_ address: UInt64, _ value: UInt64) { unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value }
public func load32(_ address: UInt64) -> UInt64 { load8(address) | load8(address + 1) << 8 | load8(address + 2) << 16 | load8(address + 3) << 24 }

/// Ends this domain with `code` (the program has a handle to its own domain).
public func exit(_ domain: UInt64, _ code: UInt64) -> Never {
    _ = sys(Call.domainKill, domain, code)
    while true {}
}

// MARK: startup and the Node transport

public enum Node { public static let attach: UInt64 = 1, inline: UInt64 = 2, call: UInt64 = 3 }

nonisolated(unsafe) var startupBuffer: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)

/// The first call of a started program: asks its parent, over the bootstrap endpoint, for its own Domain, a SchedContext and one handle
/// that the parent has chosen (0 for none).
public func startup(_ bootstrap: UInt64) -> (own: UInt64, sched: UInt64, extra: UInt64)? {
    let r = sys(Call.ipcCall, bootstrap, address(of: &startupBuffer), 0, 0x77, 3)
    guard r.status == 0, r.r2 == 3 else { return nil }
    return (startupBuffer.0, startupBuffer.1, startupBuffer.2)
}

/// Closes a raw handle nothing owns (one read from a message that is being dropped).
public func close(raw: UInt64) { _ = sys(Call.capClose, raw) }
