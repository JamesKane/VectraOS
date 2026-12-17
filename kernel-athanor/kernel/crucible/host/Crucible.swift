// [BM] The development host's Crucible (K.5: the core runs unmodified on a host). Memory is a set of 4 KiB pages a test fills,
// each backed by real memory so the atomics of lib/object can run on it; a read of a page nobody wrote counts as stray and reads
// 0, so a test can say the core read nothing it should not. (Host only: the kernel image has no Dictionary.)

enum Crucible: CrucibleSurface {
    static var ramBase: UInt64 { 0x4000_0000 }

    nonisolated(unsafe) static var pages: [UInt64: UnsafeMutableRawPointer] = unsafe [:]
    nonisolated(unsafe) static var strayReads = 0
    /// Address ranges a test says the machine cannot map (inclusive start, exclusive end), and the ranges it was asked to map.
    nonisolated(unsafe) static var unmappable: [(UInt64, UInt64)] = []
    nonisolated(unsafe) static var mapped: [(UInt64, UInt64)] = []

    static func reset() {
        let all = unsafe Array(pages.values)
        var i = 0
        while unsafe i < all.count { unsafe all[i].deallocate(); i += 1 }
        unsafe pages = [:]; unsafe strayReads = 0; unsafe unmappable = []; unsafe mapped = []
    }

    private static func page(_ address: UInt64, create: Bool) -> UnsafeMutableRawPointer? {
        let key = address & ~4095
        if let p = unsafe pages[key] { return unsafe p }
        guard create else { return nil }
        let p = unsafe UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        unsafe p.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        unsafe pages[key] = p
        return unsafe p
    }

    static func pointer(_ address: UInt64) -> UnsafeMutableRawPointer {
        unsafe page(address, create: true)! + Int(address & 4095)
    }
    static func write(_ address: UInt64, _ value: UInt64) { unsafe pointer(address).storeBytes(of: value, as: UInt64.self) }
    static func writeWord(_ address: UInt64, _ value: UInt64) { precondition(address & 7 == 0); write(address, value) }
    static func zeroPage(_ address: UInt64) {
        unsafe page(address, create: true)!.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
    }

    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> (base: UInt64, size: UInt64)? {
        for (a, b) in unsafe unmappable where base < b && base + size > a { return nil }
        unsafe mapped.append((base, base + size))
        return (base, size)
    }

    static func readWord(_ address: UInt64) -> UInt64 {
        guard address & 7 == 0, let p = unsafe page(address, create: false) else { unsafe strayReads += 1; return 0 }
        return unsafe (p + Int(address & 4095)).load(as: UInt64.self)
    }
}
