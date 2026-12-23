// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// A shared object mapped into this process, which already runs, for
/// dlopen (system/ld/native). Its code and its read-only data are the pages
/// of the Memory the file came in, which another program made runnable;
/// from its first writable segment on it has pages of this process's own,
/// which can't run. It isn't linked yet.
public struct MappedLibrary {
    /// What its link-time addresses are moved by.
    public let delta: UInt64
    /// Where it lies, and its size.
    public let base: UInt64, size: UInt64
    let pieces: [Image.Piece]

    /// Maps the object `elf`, whose file is `bytes`, the first bytes of
    /// `memory` (a handle that maps it to read and to run), at a random place.
    public init(_ name: String, _ elf: ElfImage, bytes: RawSpan, memory: borrowing Handle) throws(LoadFailure) {
        let ownSize = elf.base + elf.size - elf.ownStart
        var own: UInt64 = 0
        if ownSize > 0 {
            let made = sys(Call.memCreate, ownSize / ElfImage.pageSize, 0)  // pages made when touched
            guard made.status == 0 else { throw LoadFailure("\(name): no memory for it", Status(raw: made.status)) }
            own = made.r1
        }
        defer { if own != 0 { close(raw: own) } }  // its mapping keeps it
        var out: [Image.Piece] = []
        for i in 0..<elf.segmentCount where elf.segments[i].memsz > 0 {
            let s = elf.segments[i]
            if case .own = try SharedCode.pages(name, elf, i) { continue }
            out.append(Image.Piece(memory: memory.raw, offset: s.offset, at: s.vaddr - elf.base, length: ElfImage.wholePages(s.memsz),
                                   prot: s.executable ? Prot.read | Prot.exec : Prot.read))
        }
        if own != 0 {
            out.append(Image.Piece(memory: own, offset: 0, at: elf.ownStart - elf.base, length: ownSize, prot: Prot.read | Prot.write))
        }
        pieces = out
        base = try Image.makeView(name, out)
        size = elf.size
        delta = base &- elf.base
        for i in 0..<elf.segmentCount where elf.segments[i].vaddr >= elf.ownStart {
            SharedCode.copy(bytes, elf.segments[i], to: elf.segments[i].vaddr &+ delta)
        }
    }

    /// Lets go of it: nothing in it has run, or will.
    public func unmap() { Image.unmap(pieces[...], at: base) }
}
