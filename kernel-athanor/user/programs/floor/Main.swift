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

// The FP state is per thread: more workers than cores, each running the same dependent chain of Double and Float arithmetic twice, must all
// get what a lone thread got, however they were preempted.
nonisolated(unsafe) var fpExpected: (Double, Double, Double, Double, Double, Double, Double, Double) = (0, 0, 0, 0, 0, 0, 0, 0)
nonisolated(unsafe) var fpBad: UInt32 = 0
nonisolated(unsafe) var fpDone: UInt32 = 0
let fpWorkers: UInt32 = 8

@inline(never) func chain(_ seed: UInt64) -> Double {
    var x = Double(seed), y: Float = Float(seed) * 0.5
    var i: UInt64 = 0
    while i < 1_000_000 {
        x = x * 1.0000001 + 0.000001 * Double(i & 7)
        y = y * 0.9999999 + Float(i & 3) * 0.001
        i += 1
    }
    return x + Double(y)
}

func fpWorker(_ id: UInt64) {
    let want: Double = withUnsafeBytes(of: &fpExpected) { $0.load(fromByteOffset: Int(id) * 8, as: Double.self) }
    if chain(id + 1) != want { _ = ath_add32(address(of: &fpBad), 1) }
    if chain(id + 1) != want { _ = ath_add32(address(of: &fpBad), 1) }
    _ = ath_add32(address(of: &fpDone), 1)
    _ = sys(Call.addrWake, address(of: &fpDone), 1)
}
let fpWorkerEntry: @convention(c) (UInt64) -> Void = { fpWorker($0) }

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
    guard (try? Startup.run(at: bootstrap)) != nil else { _ = sys(Call.threadExit, 1); while true {} }
    let own = Process.own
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
    // FP state across preemption
    withUnsafeMutableBytes(of: &fpExpected) { buf in var k: UInt64 = 0; while k < 8 { buf.storeBytes(of: chain(k + 1), toByteOffset: Int(k) * 8, as: Double.self); k += 1 } }
    t = 0
    while t < fpWorkers { if startThread(fpWorkerEntry, UInt64(t)) == 0 { failed = 8 }; t += 1 }
    while true {
        let d = ath_load32(address(of: &fpDone))
        if d >= fpWorkers { break }
        _ = sys(Call.addrWait, address(of: &fpDone), UInt64(d), 0, 0)
    }
    if ath_load32(address(of: &fpBad)) != 0 { failed = 9 }
    // time
    let hz = counterHz(), a = counterNow()
    var spin = 0
    while counterNow() == a && spin < 10_000_000 { spin += 1 }
    if hz == 0 || counterNow() == a { failed = 7 }
    if failed == 0 { log("athanor: floor: heap, mutex across threads, the counter and FP state across preemption work\n") }
    exit(own, failed)
}

let workerEntry: @convention(c) (UInt64) -> Void = { worker($0) }
