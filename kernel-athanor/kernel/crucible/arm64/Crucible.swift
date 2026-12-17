// [BM] The arm64 Crucible, as far as the core uses it today (core/CrucibleSurface.swift). Memory is mapped one to one,
// so a physical address is read through a pointer. The harness files beside it (kernel/src) still call the arch_*
// functions directly: each moves behind this enum in the slice that rewrites it.
import KernelC

enum Crucible: CrucibleSurface, CrucibleTranslation {
    #if BOARD
    static var ramBase: UInt64 { 0x1_0000_0000 }   // the board's RAM below 4 GiB is firmware's and a hole; this is conventional memory
    #else
    static var ramBase: UInt64 { 0x4000_0000 }
    #endif

    @inline(__always) static func readWord(_ address: UInt64) -> UInt64 {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee
    }
    @inline(__always) static func pointer(_ address: UInt64) -> UnsafeMutableRawPointer {
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!
    }
    @inline(__always) static func writeWord(_ address: UInt64, _ value: UInt64) {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
    }
    static func zeroPage(_ address: UInt64) { arch_zero_page(address) }

    // The direct map. The boot table (start.S) maps the device blocks, the kernel's two GiB, the user window and bootfs's GiB; every
    // other RAM the loader left is mapped here, from the range table, in 1 GiB blocks where a GiB is whole and in 2 MiB
    // blocks elsewhere (design 07 §4). Level-2 tables come from a pool in .bss.
    nonisolated(unsafe) private static var poolUsed: UInt64 = 0
    private static let gib: UInt64 = 1 << 30, mib2: UInt64 = 2 << 20
    private static let leaf: UInt64 = (1 << 0) | (1 << 2) | (1 << 10) | (3 << 8) | (1 << 53) | (1 << 54)   // normal, AF, inner-shareable, never executable

    static func mapDirect(_ base: UInt64, _ size: UInt64, writable: Bool) -> (base: UInt64, size: UInt64)? {
        guard size > 0, base + size > base, base + size <= 512 * gib else { return nil }   // the table maps 39 bits
        let l1 = arch_l1_table()
        let attrs = writable ? leaf : leaf | (1 << 7)                                       // AP[2]: read-only
        var lo = base, hi = base + size
        var g = base >> 30
        while g <= (base + size - 1) >> 30 {
            let gStart = g << 30
            let from = max(base, gStart), to = min(base + size, gStart + gib)
            let slot = l1 + g * 8
            var entry = readWord(slot)
            if entry & 3 == 1 {                                       // a block already: ours only if identity and normal memory
                guard entry & 0xffff_ffff_f000 == gStart, (entry >> 2) & 7 == 1 else { return nil }
                if !writable || entry & (1 << 7) == 0 { g += 1; continue }   // as it is is enough
                // Read-only (bootfs's GiB) and RAM beyond it is wanted writable: the block becomes 512 leaves that keep its
                // attributes (break before make: the entry is cleared and the TLB flushed before the table goes in).
                guard poolUsed < 16 else { return nil }
                let table = arch_dmap_pool() + poolUsed * 4096
                poolUsed += 1
                var i: UInt64 = 0
                while i < 512 { writeWord(table + i * 8, (gStart + i * mib2) | (entry & ~0x0000_ffff_ffff_f000)); i += 1 }
                writeWord(slot, 0); arch_dsb_ishst(); arch_tlb_flush_all()
                entry = table | 3
                writeWord(slot, entry); arch_dsb_ishst(); arch_tlb_flush_all()
            }
            if entry == 0, from == gStart, to == gStart + gib {       // a whole GiB: one block
                writeWord(slot, gStart | attrs)
            } else {                                                  // 2 MiB blocks inside a level-2 table
                if entry != 0 && entry & 3 != 3 { return nil }
                var table = entry & 0xffff_ffff_f000
                let a = (from + mib2 - 1) & ~(mib2 - 1), b = to & ~(mib2 - 1)
                if entry != 0, !writable, covered(table, gStart, from, to) { g += 1; continue }   // its leaves are there already
                if g == base >> 30 { lo = a }
                if g == (base + size - 1) >> 30 { hi = b }
                guard b > a else { return nil }
                if entry == 0 {
                    guard poolUsed < 16 else { return nil }
                    table = arch_dmap_pool() + poolUsed * 4096
                    poolUsed += 1
                    writeWord(slot, table | 3)
                }
                var m = a
                while m < b { writeWord(table + ((m - gStart) >> 21) * 8, m | attrs); m += mib2 }
            }
            g += 1
        }
        arch_dsb_ishst(); arch_tlb_flush_all()
        return hi > lo ? (lo, hi - lo) : nil
    }

    /// Every 2 MiB leaf of `table` that `[from, to)` touches is a valid identity block of normal memory.
    private static func covered(_ table: UInt64, _ gStart: UInt64, _ from: UInt64, _ to: UInt64) -> Bool {
        var m = from & ~(mib2 - 1)
        while m < to {
            let e = readWord(table + ((m - gStart) >> 21) * 8)
            if e & 3 != 1 || e & 0xffff_ffff_f000 != m || (e >> 2) & 7 != 1 { return false }
            m += mib2
        }
        return true
    }
}

// MARK: translation. Built in slice 4b (the user half of the page tables); until then no address space can be made.
extension Crucible {
    static var userLimit: UInt64 { 1 << 39 }
    static func newRoot(tableFrame: () -> UInt64?) -> UInt64? { nil }
    static func map(_ root: UInt64, _ va: UInt64, _ pa: UInt64, _ access: Access, tableFrame: () -> UInt64?) -> Bool { false }
    static func unmap(_ root: UInt64, _ va: UInt64) -> UInt64? { nil }
    static func protect(_ root: UInt64, _ va: UInt64, _ access: Access) -> Bool { false }
    static func translate(_ root: UInt64, _ va: UInt64) -> (pa: UInt64, access: Access)? { nil }
    static func destroyRoot(_ root: UInt64, release: (UInt64) -> Void) {}
}
