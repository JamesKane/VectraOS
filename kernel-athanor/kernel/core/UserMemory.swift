// [BM] The kernel's only way into a domain's memory (K.12: syscalls touch user memory only through here): whole 8-byte words at an
// 8-aligned address, a page filled first if it is a zero-fill one that nobody has touched, and refused if no mapping allows the access.
// A domain's memory is reached through its mappings' physical pages, so it works for any domain from any core.

enum UserMemory {
    private static func physical(_ domain: UInt64, _ va: UInt64, _ want: Access) -> UInt64? {
        if let t = Crucible.translate(Domain.root(domain), va), t.access.bits & want.bits == want.bits { return t.pa }
        guard Domain.fault(domain, va & ~4095, want: want), let t = Crucible.translate(Domain.root(domain), va), t.access.bits & want.bits == want.bits else { return nil }
        return t.pa
    }

    /// `words` words from `domain`'s `va` into the kernel at `to`. `false`: unaligned, outside user space, unmapped or unreadable.
    static func read(_ domain: UInt64, _ va: UInt64, words: UInt64, to: UInt64) -> Bool {
        guard va & 7 == 0, words <= 512, va >= Domain.firstMappable, va + words * 8 <= Crucible.userLimit else { return false }
        var i: UInt64 = 0
        while i < words {
            guard let pa = physical(domain, va + i * 8, .read) else { return false }
            Crucible.writeWord(to + i * 8, Crucible.readWord(pa))
            i += 1
        }
        return true
    }

    /// `count` bytes (at most 256) from `domain`'s `va`, any alignment, into the kernel at `to` (8-aligned). `false`: not readable.
    static func readBytes(_ domain: UInt64, _ va: UInt64, count: UInt64, to: UInt64) -> Bool {
        guard count <= 256, va >= Domain.firstMappable, va + count <= Crucible.userLimit else { return false }
        var i: UInt64 = 0
        while i < count {
            guard let pa = physical(domain, va + i, .read) else { return false }
            let b = (Crucible.readWord(pa & ~7) >> ((pa & 7) * 8)) & 0xff
            let w = to + (i & ~7)
            Crucible.writeWord(w, (Crucible.readWord(w) & ~(0xff << ((i & 7) * 8))) | b << ((i & 7) * 8))
            i += 1
        }
        return true
    }

    /// `words` words from the kernel at `from` into `domain`'s `va`.
    static func write(_ domain: UInt64, _ va: UInt64, words: UInt64, from: UInt64) -> Bool {
        guard va & 7 == 0, words <= 512, va >= Domain.firstMappable, va + words * 8 <= Crucible.userLimit else { return false }
        var i: UInt64 = 0
        while i < words {
            guard let pa = physical(domain, va + i * 8, .write) else { return false }
            Crucible.writeWord(pa, Crucible.readWord(from + i * 8))
            i += 1
        }
        return true
    }

    /// `bytes` bytes (a multiple of 8) from `domain`'s `va` (8-aligned) into the kernel's physical memory at `to`: a page at a time, one translation each.
    static func copyOut(_ domain: UInt64, _ va: UInt64, bytes: UInt64, to: UInt64) -> Bool {
        guard va & 7 == 0, bytes & 7 == 0, va >= Domain.firstMappable, va + bytes <= Crucible.userLimit, va + bytes >= va else { return false }
        var at: UInt64 = 0
        while at < bytes {
            guard let pa = physical(domain, va + at, .read) else { return false }
            let n = min(bytes - at, 4096 - ((va + at) & 4095))
            var w: UInt64 = 0
            while w < n { Crucible.writeWord(to + at + w, Crucible.readWord(pa + w)); w += 8 }
            at += n
        }
        return true
    }
}
