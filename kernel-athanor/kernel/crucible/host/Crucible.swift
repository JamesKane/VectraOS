// [BM] The development host's Crucible (K.5: the core runs unmodified on a host). Memory is a sparse map of words a test
// fills; a read of a word nobody wrote counts as stray and reads 0, so a test can say the core read nothing it should
// not. (Host only: the kernel image has no Dictionary.)

enum Crucible: CrucibleSurface {
    static var ramBase: UInt64 { 0x4000_0000 }

    nonisolated(unsafe) static var memory: [UInt64: UInt64] = [:]
    nonisolated(unsafe) static var strayReads = 0

    static func writeWord(_ address: UInt64, _ value: UInt64) { precondition(address & 7 == 0); write(address, value) }
    /// Address ranges a test says the machine cannot map (inclusive start, exclusive end).
    nonisolated(unsafe) static var unmappable: [(UInt64, UInt64)] = []
    nonisolated(unsafe) static var mapped: [(UInt64, UInt64)] = []
    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> (base: UInt64, size: UInt64)? {
        for (a, b) in unsafe unmappable where base < b && base + size > a { return nil }
        unsafe mapped.append((base, base + size))
        return (base, size)
    }
    static func zeroPage(_ address: UInt64) {
        var a = address & ~4095
        while a < (address & ~4095) + 4096 { unsafe memory[a] = 0; a += 8 }
    }

    static func reset() { unsafe memory = [:]; unsafe strayReads = 0; unsafe unmappable = []; unsafe mapped = [] }
    static func write(_ address: UInt64, _ value: UInt64) { unsafe memory[address] = value }

    static func readWord(_ address: UInt64) -> UInt64 {
        guard address & 7 == 0, let value = unsafe memory[address] else { unsafe strayReads += 1; return 0 }
        return value
    }
}
