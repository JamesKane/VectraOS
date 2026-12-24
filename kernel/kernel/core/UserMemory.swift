// [BM] The kernel's only way into a domain's memory (K.12: syscalls touch user memory only through here): whole 8-byte words at an
// 8-aligned address, a page filled first if it is a zero-fill one that nobody has touched, and refused if no mapping allows the access.
// A domain's memory is reached through its mappings' physical pages, so it works for any domain from any core. Each page's part is copied
// under that domain's lock (`Domain.withPage`): another thread's unmap, or a shrink of the memory mapped there, waits for it, so the frame
// is not freed, and given to somebody else, in the middle. The lock goes back between pages.

enum UserMemory {
    /// Calls `body` with each page's part of `[va, va + bytes)`: its physical address, its offset in the range and its length.
    private static func pages(_ domain: UInt64, _ va: UInt64, _ bytes: UInt64, _ want: Access, _ body: (UInt64, UInt64, UInt64) -> Void) -> Bool {
        var at: UInt64 = 0
        while at < bytes {
            let n = min(bytes - at, 4096 - ((va + at) & 4095))
            guard Domain.withPage(domain, va + at, want: want, { body($0, at, n) }) else { return false }
            at += n
        }
        return true
    }

    /// `words` words from `domain`'s `va` into the kernel at `to`. `false`: unaligned, outside user space, unmapped or unreadable.
    static func read(_ domain: UInt64, _ va: UInt64, words: UInt64, to: UInt64) -> Bool {
        guard va & 7 == 0, words <= 512, va >= Domain.firstMappable, va < Crucible.userLimit, va + words * 8 <= Crucible.userLimit else { return false }
        return pages(domain, va, words * 8, .read) { pa, at, n in
            var i: UInt64 = 0
            while i < n { Crucible.writeWord(to + at + i, Crucible.readWord(pa + i)); i += 8 }
        }
    }

    /// `count` bytes (at most 256) from `domain`'s `va`, any alignment, into the kernel at `to` (8-aligned). `false`: not readable.
    static func readBytes(_ domain: UInt64, _ va: UInt64, count: UInt64, to: UInt64) -> Bool {
        guard count <= 256, va >= Domain.firstMappable, va < Crucible.userLimit, va + count <= Crucible.userLimit else { return false }
        return pages(domain, va, count, .read) { pa, at, n in
            var i: UInt64 = 0
            while i < n {
                let from = pa + i, b = (Crucible.readWord(from & ~7) >> ((from & 7) * 8)) & 0xff
                let k = at + i, w = to + (k & ~7)
                Crucible.writeWord(w, (Crucible.readWord(w) & ~(0xff << ((k & 7) * 8))) | b << ((k & 7) * 8))
                i += 1
            }
        }
    }

    /// `words` words from the kernel at `from` into `domain`'s `va`.
    static func write(_ domain: UInt64, _ va: UInt64, words: UInt64, from: UInt64) -> Bool {
        guard va & 7 == 0, words <= 512, va >= Domain.firstMappable, va < Crucible.userLimit, va + words * 8 <= Crucible.userLimit else { return false }
        return pages(domain, va, words * 8, .write) { pa, at, n in
            var i: UInt64 = 0
            while i < n { Crucible.writeWord(pa + i, Crucible.readWord(from + at + i)); i += 8 }
        }
    }

    /// `bytes` bytes (a multiple of 8) from `domain`'s `va` (8-aligned) into the kernel's physical memory at `to`.
    static func copyOut(_ domain: UInt64, _ va: UInt64, bytes: UInt64, to: UInt64) -> Bool {
        guard va & 7 == 0, bytes & 7 == 0, va >= Domain.firstMappable, va < Crucible.userLimit, bytes <= Crucible.userLimit - va else { return false }
        return pages(domain, va, bytes, .read) { pa, at, n in
            var w: UInt64 = 0
            while w < n { Crucible.writeWord(to + at + w, Crucible.readWord(pa + w)); w += 8 }
        }
    }
}
