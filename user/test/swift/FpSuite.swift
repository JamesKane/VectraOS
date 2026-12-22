import CroiRuntime

@_extern(c, "fp_suite_mine") func fpSuiteMine() -> UInt64
@_extern(c, "fp_suite_new") func fpSuiteNew() -> UInt64
@_extern(c, "fp_suite_aligned") func fpSuiteAligned() -> Int32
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
        print("swift: fp passed")
    }
}
