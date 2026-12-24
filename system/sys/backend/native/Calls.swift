// SPDX-License-Identifier: BSD-3-Clause

// How Sys reaches the Athanor kernel: `sys`, one typed wrapper over the
// assembly `ath_call` (call_arm64.S, call_amd64.S), and the few helpers the
// typed API and the programs use: a call's check, the console write, and
// loads and stores at addresses the kernel hands out.

@_extern(c, "ath_call") public func ath_call(_ block: UnsafeMutablePointer<UInt64>)
@_extern(c, "ath_thread_word") public func ath_thread_word() -> UInt64
@_extern(c, "ath_thread_leave") func ath_thread_leave(_ domain: UInt64, _ stack: UInt64, _ length: UInt64)
@_extern(c, "ath_touch") public func ath_touch(_ address: UInt64)

/// A call's status and four results.
public struct Reply { public var status: UInt64; public var r1: UInt64; public var r2: UInt64; public var r3: UInt64; public var r4: UInt64 }

extension Reply {
    /// Throws the call's status unless it is Ok.
    @inline(__always) public func check() throws(Status) {
        if status != 0 { throw Status(raw: status) }
    }
}

/// Makes call `number` with up to six arguments.
@inline(never)
public func sys(_ number: UInt64, _ a0: UInt64 = 0, _ a1: UInt64 = 0, _ a2: UInt64 = 0, _ a3: UInt64 = 0, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> Reply {
    var block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (number, a0, a1, a2, a3, a4, a5, 0)
    withUnsafeMutablePointer(to: &block) { p in
        p.withMemoryRebound(to: UInt64.self, capacity: 8) { ath_call($0) }
    }
    return Reply(status: block.0, r1: block.1, r2: block.2, r3: block.3, r4: block.4)
}

/// Gives up the rest of this thread's slice: it goes to the back of its priority's queue.
public func yieldSlice() { _ = sys(Call.sched, SchedOp.yield) }

/// Writes `text` to the console (the domain needs the LOG authority).
public func log(_ text: StaticString) { _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe text.utf8Start)), UInt64(text.utf8CodeUnitCount)) }

/// The address of a global the kernel reads or writes: globals, so the compiler assumes any call may change them.
public func address<T>(of value: inout T) -> UInt64 { withUnsafeMutablePointer(to: &value) { UInt64(UInt(bitPattern: $0)) } }

public func load64(_ address: UInt64) -> UInt64 { unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee }
public func load8(_ address: UInt64) -> UInt64 { UInt64(unsafe UnsafePointer<UInt8>(bitPattern: UInt(address))!.pointee) }
public func store8(_ address: UInt64, _ value: UInt64) { unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!.pointee = UInt8(truncatingIfNeeded: value) }
public func store64(_ address: UInt64, _ value: UInt64) { unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value }
public func load32(_ address: UInt64) -> UInt64 { load8(address) | load8(address + 1) << 8 | load8(address + 2) << 16 | load8(address + 3) << 24 }
func ld32(_ address: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: load32(address)) }

/// Ends `domain` with `code` (a program's own is `Process.own`).
public func exit(_ domain: UInt64, _ code: UInt64) -> Never {
    _ = sys(Call.domainKill, domain, code)
    while true {}
}

/// Closes a raw handle nothing owns (one read from a message that is being dropped).
public func close(raw: UInt64) { _ = sys(Call.capClose, raw) }
