import CroiRuntime

@_extern(c, "fp_suite_mine") func fpSuiteMine() -> UInt64
@_extern(c, "fp_suite_new") func fpSuiteNew() -> UInt64
@_extern(c, "fp_suite_new_lanes") func fpSuiteNewLanes() -> Int32
@_extern(c, "fp_suite_keep") func fpSuiteKeep(_ id: UInt32, _ rounds: UInt32, _ most: UInt32) -> UInt64
@_extern(c, "fp_suite_moved") func fpSuiteMoved() -> Int32
@_extern(c, "fp_suite_shared") func fpSuiteShared() -> Int32
@_extern(c, "fp_suite_aligned") func fpSuiteAligned() -> Int32
@_extern(c, "fp_suite_baseline") func fpSuiteBaseline() -> Int32
@_extern(c, "fp_suite_extended") func fpSuiteExtended() -> Int32
@_extern(c, "fp_suite_precision_honoured") func fpSuitePrecisionHonoured() -> Int32

/// A thread's floating-point state on amd64: what it starts with (the
/// System V ABI, "Registers and the Stack Frame"), and that it is its own.
enum FpSuite {
    /// Control word 0x37f (every exception masked, 64 bits of precision),
    /// an empty register stack, MXCSR 0x1f80.
    static let start: UInt64 = 0x37f | 0xffff << 16 | 0x1f80 << 32

    static func run() {
        check(Int64(bitPattern: fpSuiteMine()), is: Int64(bitPattern: start), "the first thread's control, tag and MXCSR words")
        check(Int64(bitPattern: fpSuiteNew()), is: Int64(bitPattern: start), "a new thread's, at its first instruction")
        check(fpSuiteExtended() == 1, "long double keeps 64 bits in the first thread")
        var thread = pthread_t(0)
        var kept: UnsafeMutableRawPointer? = nil
        check(unsafe pthread_create(&thread, nil, { _ in unsafe UnsafeMutableRawPointer(bitPattern: Int(fpSuiteExtended())) }, nil) == 0, "a thread")
        check(unsafe pthread_join(thread, &kept) == 0, "a thread ends")
        check(unsafe Int(bitPattern: kept) == 1, "and in another")
        print(fpSuitePrecisionHonoured() == 1 ? "swift: fp: the precision field is honoured" : "swift: fp: the precision field is ignored here")
        check(fpSuiteAligned() == 1, "the first thread's stack is aligned")
        check(unsafe pthread_create(&thread, nil, { _ in unsafe UnsafeMutableRawPointer(bitPattern: Int(fpSuiteAligned())) }, nil) == 0, "a thread")
        check(unsafe pthread_join(thread, &kept) == 0 && Int(bitPattern: kept) == 1, "and another's")
        check(Int64(fpSuiteBaseline()), is: 8, "AVX and F16C arithmetic, eight lanes")
        keep()
        // After threads that filled every register on every core, a new one finds none of it.
        for _ in 0..<16 {
            check(Int64(bitPattern: fpSuiteNew()), is: Int64(bitPattern: start), "a new thread's words, after others")
            check(Int64(fpSuiteNewLanes()), is: 0, "a new thread's ymm registers are zero")
        }
        print("swift: fp passed")
    }

    static let threads = 8

    /// More threads than cores, each with its own values in ymm0 to ymm15,
    /// MXCSR and x87 through yields, waits and the ends of its slices.
    static func keep() {
        var started = InlineArray<8, pthread_t>(repeating: 0)
        for i in 0..<threads {
            check(unsafe pthread_create(&started[i], nil, { id in
                unsafe UnsafeMutableRawPointer(bitPattern: UInt(fpSuiteKeep(UInt32(UInt(bitPattern: id)), 400, 20000)))
            }, UnsafeMutableRawPointer(bitPattern: i + 1)) == 0, "a thread with values of its own")
        }
        for i in 0..<threads {
            var wrong: UnsafeMutableRawPointer? = nil
            check(unsafe pthread_join(started[i], &wrong) == 0, "it ends")
            check(unsafe Int64(Int(bitPattern: wrong)), is: 0, "registers that weren't its own")
        }
        check(fpSuiteMoved() == 1, "a thread went on on another core")
        check(fpSuiteShared() == 1, "two threads took turns on a core")
    }
}
