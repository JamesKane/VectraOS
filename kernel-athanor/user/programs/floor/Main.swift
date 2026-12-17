// [BM] floor: exercises the floor of a user program: the heap (arrays, a class, an aligned block), the futex mutex under three threads,
// and the counter. Started by userboot, which answers its bootstrap call with its own Domain and a SchedContext.

import Sys
nonisolated(unsafe) var request: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
nonisolated(unsafe) var counter: UInt64 = 0
nonisolated(unsafe) var counterLock: UInt32 = 0
nonisolated(unsafe) var done: UInt32 = 0
nonisolated(unsafe) var freed: UInt64 = 0

final class Probe {
    var value: UInt64
    init(_ v: UInt64) { value = v }
    deinit { freed += 1 }
}

let perThread: UInt64 = 2000
let threadCount: UInt32 = 3

func worker(_ id: UInt64) {
    var i: UInt64 = 0
    while i < perThread {
        lock(address(of: &counterLock))
        counter += 1
        unlock(address(of: &counterLock))
        i += 1
    }
    _ = ath_add32(address(of: &done), 1)
    _ = sys(Call.addrWake, address(of: &done), 1)
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    let r = sys(Call.ipcCall, bootstrap, address(of: &request), 0, 0x77, 3)
    if r.status != 0 || r.r2 != 3 { _ = sys(Call.threadExit, 1); while true {} }
    let own = request.0
    floorInit(domain: own, sched: request.1)
    var failed: UInt64 = 0
    // the heap: an array that grows (copies through malloc, free), a class, a block aligned to 4096
    var numbers: [UInt64] = []
    var i: UInt64 = 0
    while i < 5000 { numbers.append(i * 3); i += 1 }
    var sum: UInt64 = 0
    for n in numbers { sum &+= n }
    if sum != 3 * (4999 * 5000 / 2) { failed = 1 }
    do { let p = Probe(41); p.value += 1; if p.value != 42 { failed = 2 } }
    if freed != 1 { failed = 3 }
    var out: UnsafeMutableRawPointer? = nil
    if posix_memalign(&out, 4096, 100) != 0 || UInt(bitPattern: out) & 4095 != 0 { failed = 4 } else { free(out) }
    // threads and the mutex
    var t: UInt32 = 0
    while t < threadCount {
        if startThread(workerEntry, UInt64(t)) == 0 { failed = 5 }
        t += 1
    }
    while true {
        let d = ath_load32(address(of: &done))
        if d >= threadCount { break }
        _ = sys(Call.addrWait, address(of: &done), UInt64(d), 0, 0)
    }
    if counter != perThread * UInt64(threadCount) { failed = 6 }
    // time
    let hz = counterHz(), a = counterNow()
    var spin = 0
    while counterNow() == a && spin < 10_000_000 { spin += 1 }
    if hz == 0 || counterNow() == a { failed = 7 }
    if failed == 0 { log("athanor: floor: heap, mutex across threads and the counter work\n") }
    exit(own, failed)
}

let workerEntry: @convention(c) (UInt64) -> Void = { worker($0) }
