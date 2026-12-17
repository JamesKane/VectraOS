// [BM] The development host's Crucible (K.5: the core runs unmodified on a host). Memory is a sparse map of words a test
// fills; a read of a word nobody wrote counts as stray and reads 0, so a test can say the core read nothing it should
// not. (Host only: the kernel image has no Dictionary.)

enum Crucible: CrucibleSurface {
    static var ramBase: UInt64 { 0x4000_0000 }

    nonisolated(unsafe) static var memory: [UInt64: UInt64] = [:]
    nonisolated(unsafe) static var strayReads = 0

    static func reset() { unsafe memory = [:]; unsafe strayReads = 0 }
    static func write(_ address: UInt64, _ value: UInt64) { unsafe memory[address] = value }

    static func readWord(_ address: UInt64) -> UInt64 {
        guard address & 7 == 0, let value = unsafe memory[address] else { unsafe strayReads += 1; return 0 }
        return value
    }
}
