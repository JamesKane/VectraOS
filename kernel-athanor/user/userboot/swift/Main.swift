// [BM] userboot, in Embedded Swift: the first user program, loaded from bootfs by the kernel into a domain of its own. It does what the
// assembly version did (log, read the support page, bind a fault endpoint, start a thread that faults, answer ResumeAt, take the thread's
// ordinary call) through `Sys`, the typed layer over `ath_call`, and adds the memory calls: the child's stack is a Memory it makes and maps.
// Each step that fails ends the domain with its own number as the exit code; success ends it with 0.

@_extern(c, "ath_call") func ath_call(_ block: UnsafeMutablePointer<UInt64>)
@_extern(c, "ath_thread_word") func ath_thread_word() -> UInt64
@_extern(c, "ath_touch") func ath_touch(_ address: UInt64)

/// A call's status and four results.
struct Reply { var status: UInt64; var r1: UInt64; var r2: UInt64; var r3: UInt64; var r4: UInt64 }

enum Call {
    static let memCreate: UInt64 = 5, vmMap: UInt64 = 6, schedCreate: UInt64 = 9, threadCreate: UInt64 = 10, threadStart: UInt64 = 11
    static let threadExit: UInt64 = 12, ipcCall: UInt64 = 16, ipcRecv: UInt64 = 17, ipcReply: UInt64 = 18, endpointCreate: UInt64 = 20
    static let domainKill: UInt64 = 29, faultBind: UInt64 = 30, logWrite: UInt64 = 32
}

@inline(never)
func sys(_ number: UInt64, _ a0: UInt64 = 0, _ a1: UInt64 = 0, _ a2: UInt64 = 0, _ a3: UInt64 = 0, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> Reply {
    var block: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (number, a0, a1, a2, a3, a4, a5, 0)
    unsafe withUnsafeMutablePointer(to: &block) { p in
        unsafe p.withMemoryRebound(to: UInt64.self, capacity: 8) { unsafe ath_call($0) }
    }
    return Reply(status: block.0, r1: block.1, r2: block.2, r3: block.3, r4: block.4)
}

func log(_ text: StaticString) { _ = sys(Call.logWrite, UInt64(UInt(bitPattern: unsafe text.utf8Start)), UInt64(text.utf8CodeUnitCount)) }

func die(_ step: UInt64, _ domain: UInt64) -> Never {
    _ = sys(Call.domainKill, domain, step)
    while true {}
}

let supportPage: UInt64 = 0x7f_ffff_e000
let faultAddress: UInt64 = 0x28_0000_0000
let threadWord: UInt64 = 0x7157

nonisolated(unsafe) var childEndpoint: UInt64 = 0
// Memory the kernel reads and writes through its address: globals, so the compiler does not assume a call leaves them alone.
nonisolated(unsafe) var threadCell: UInt64 = 0x7157
nonisolated(unsafe) var ipcBuffer: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)
nonisolated(unsafe) var childTag: UInt64 = 0

@_cdecl("userboot_main")
public func userbootMain(_ domain: UInt64) {
    log("athanor: userboot runs in its own domain, loaded from bootfs\n")
    let support = unsafe UnsafePointer<UInt64>(bitPattern: UInt(supportPage))!
    if unsafe support[0] != 1 { die(20, domain) }                       // the ABI version
    if unsafe support[2] == 0 { die(21, domain) }                       // the counter's rate
    let ep = sys(Call.endpointCreate)
    if ep.status != 0 { die(1, domain) }
    if sys(Call.faultBind, domain, ep.r1).status != 0 { die(2, domain) }
    let sched = sys(Call.schedCreate, 0, 5, 2, 0, 0)
    if sched.status != 0 { die(3, domain) }
    // The child's stack: one page of Memory, mapped read-write.
    let mem = sys(Call.memCreate, 1, 0)
    if mem.status != 0 { die(30, domain) }
    let map = sys(Call.vmMap, domain, mem.r1, 0, 4096, 0, 3)
    if map.status != 0 { die(31, domain) }
    // The thread pointer points at a stack word the child reads back.
    let tls = withUnsafeMutablePointer(to: &threadCell) { UInt64(UInt(bitPattern: $0)) }
    let entry = UInt64(unsafe unsafeBitCast(childMain as @convention(c) (UInt64) -> Void, to: UInt.self))
    let thread = sys(Call.threadCreate, domain, sched.r1, entry, map.r1 + 4096, ep.r1, tls)
    if thread.status != 0 { die(4, domain) }
    if sys(Call.threadStart, thread.r1).status != 0 { die(5, domain) }
    let bufferAddress = withUnsafeMutablePointer(to: &ipcBuffer) { UInt64(UInt(bitPattern: $0)) }
    let fault = sys(Call.ipcRecv, ep.r1, bufferAddress, 8)                          // its fault, as a call
    if fault.status != 0 { die(6, domain) }
    if fault.r3 != 8 | (1 << 63) { die(7, domain) }                                 // 8 words, from the kernel
    if ipcBuffer.1 != 1 { die(8, domain) }                                             // kind: unmapped
    if ipcBuffer.2 != faultAddress { die(9, domain) }
    let recover = UInt64(unsafe unsafeBitCast(recoverMain as @convention(c) () -> Void, to: UInt.self))
    ipcBuffer.0 = recover
    if sys(Call.ipcReply, fault.r1, bufferAddress, 1, 1).status != 0 { die(10, domain) }          // ResumeAt
    let call = sys(Call.ipcRecv, ep.r1, bufferAddress, 8)                           // the thread's own call
    if call.status != 0 { die(11, domain) }
    if call.r3 != 0 { die(12, domain) }
    if call.r2 != 0x55 { die(13, domain) }                                          // its thread pointer was right
    _ = sys(Call.ipcReply, call.r1, bufferAddress, 0, 0)
    log("athanor: userboot: a fault became a call and its thread resumed at the recovery address\n")
    die(0, domain)
}

@_cdecl("child_main")
func childMain(_ endpoint: UInt64) {
    childEndpoint = endpoint
    childTag = ath_thread_word() == threadWord ? 0x55 : 0x66
    ath_touch(faultAddress)                                                          // faults; answered with ResumeAt recoverMain
    _ = sys(Call.threadExit, 99)
}

@_cdecl("recover_main")
func recoverMain() {
    let buffer = withUnsafeMutablePointer(to: &ipcBuffer) { UInt64(UInt(bitPattern: $0)) }
    _ = sys(Call.ipcCall, childEndpoint, buffer, 0, childTag, 0)             // a buffer even for no words
    _ = sys(Call.threadExit, 0)
    while true {}
}
