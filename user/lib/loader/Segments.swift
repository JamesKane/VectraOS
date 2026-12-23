// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// Why a program couldn't be loaded: a message naming the object, and the
/// status to return.
public struct LoadFailure: Error {
    public let message: String
    public let status: Status

    public init(_ message: String, _ status: Status = .invalid) {
        self.message = message
        self.status = status
    }
}

/// One object (the program or a library) as it is loaded into a process:
/// its code, one sealed Memory for every process (SharedCode); its other
/// read-only segments, the boot image's own pages; and from its first
/// writable segment on, a Memory of this process's own, which relocation
/// writes and which can't be mapped executable. While the set is linked it
/// is all mapped here (the view), at one distance from its link-time
/// addresses: what is shared read only, the rest writable.
struct Image {
    let name: String
    let elf: ElfImage
    /// Where its lowest segment goes in the new domain.
    let runs: UInt64
    /// Where its file is in the image that `shared` maps from.
    let file: UInt64
    let shared: SharedCode
    /// The code's Memory, which is SharedCode's, and this process's own (0
    /// for none).
    let code: UInt64
    let own: UInt64
    let view: UInt64
    let pieces: [Piece]
    /// Where its program headers run, and how many there are.
    let phdr: UInt64, phnum: UInt64

    /// What its link-time addresses are moved by, there and here.
    var delta: UInt64 { runs &- elf.base }
    var viewDelta: UInt64 { view &- elf.base }
    /// The process's own pages here, which relocation may write.
    var writableView: (start: UInt, end: UInt) { (UInt(elf.ownStart &+ viewDelta), UInt(view + elf.size)) }

    /// The image of `elf`, whose file is `bytes`, at `file` in `shared`'s
    /// image, with the build ID `build`, to run at `runs`.
    init(_ name: String, _ elf: ElfImage, bytes: RawSpan, file: UInt64, build: [UInt8], runs: UInt64,
         shared: SharedCode) throws(LoadFailure) {
        code = elf.codeSize == 0 ? 0 : try shared.code(name, elf, bytes: bytes, file: file, build: build)
        self.name = name
        self.elf = elf
        self.runs = runs
        self.file = file
        self.shared = shared
        let ownSize = elf.base + elf.size - elf.ownStart
        var memory: UInt64 = 0
        if ownSize > 0 {
            let made = sys(Call.memCreate, ownSize / ElfImage.pageSize, 0)  // pages made when touched
            guard made.status == 0 else { throw LoadFailure("\(name): no memory for it", Status(raw: made.status)) }
            memory = made.r1
        }
        own = memory
        pieces = Self.pieces(elf, file: file, own: memory, image: shared.image)
        do throws(LoadFailure) {
            view = try Self.makeView(name, pieces)
        } catch {
            if memory != 0 { close(raw: memory) }
            throw error
        }
        let bad = ElfImage.Error("header")
        let phoff = (try? bytes.elfRead(UInt64.self, at: 32, else: bad)) ?? 0
        phnum = UInt64((try? bytes.elfRead(UInt16.self, at: 56, else: bad)) ?? 0)
        var headers: UInt64 = 0
        for i in 0..<elf.segmentCount {
            let s = elf.segments[i]
            if phoff >= s.offset, phoff - s.offset < s.filesz { headers = s.vaddr + (phoff - s.offset) &+ (runs &- elf.base) }
            if s.vaddr >= elf.ownStart { SharedCode.copy(bytes, s, to: view + (s.vaddr - elf.base)) }
        }
        phdr = headers
    }

    /// One piece of the view: `length` bytes of `memory` from `offset`,
    /// `at` bytes into the object.
    struct Piece {
        var memory: UInt64, offset: UInt64, at: UInt64, length: UInt64, prot: UInt64
    }

    /// The view's pieces: the segments that are shared, code too, as the
    /// file's pages, and this process's own pages.
    static func pieces(_ elf: ElfImage, file: UInt64, own: UInt64, image: UInt64) -> [Piece] {
        var out: [Piece] = []
        for i in 0..<elf.segmentCount where elf.segments[i].vaddr < elf.ownStart && elf.segments[i].filesz > 0 {
            let s = elf.segments[i]
            let p = Piece(memory: image, offset: file + s.offset, at: s.vaddr - elf.base, length: ElfImage.wholePages(s.filesz),
                          prot: Prot.read)
            // One mapping where the file goes on as the object does: a domain has few.
            if let l = out.last, l.at + l.length == p.at, l.offset + l.length == p.offset {
                out[out.count - 1].length += p.length
            } else {
                out.append(p)
            }
        }
        if own != 0 {
            let at = elf.ownStart - elf.base
            out.append(Piece(memory: own, offset: 0, at: at, length: elf.size - at, prot: Prot.read | Prot.write))
        }
        return out
    }

    /// Maps the view at a random place, where the kernel puts nothing it is
    /// left to place itself: at another if something is in the way.
    static func makeView(_ name: String, _ pieces: [Piece]) throws(LoadFailure) -> UInt64 {
        var status: UInt64 = 0
        for _ in 0..<8 {
            let place = try Program.firstPlace()
            var mapped = 0
            status = 0
            while mapped < pieces.count {
                let p = pieces[mapped]
                status = sys(Call.vmMap, Process.own, p.memory, p.offset, p.length, place + p.at, p.prot).status
                if status != 0 { break }
                mapped += 1
            }
            if status == 0 { return place }
            unmap(pieces[..<mapped], at: place)
            guard status == UInt64(Status.invalid.rawValue) else { break }  // what a place taken answers
        }
        throw LoadFailure("\(name): can't map it to link", Status(raw: status))
    }

    static func unmap(_ pieces: ArraySlice<Piece>, at place: UInt64) {
        for p in pieces { _ = sys(Call.vmUnmap, Process.own, place + p.at, p.length) }
    }

    /// Its executable segments where they run in the new domain, from the file `path`.
    func loaded(_ path: String) -> [LoadedCode] {
        var out: [LoadedCode] = []
        for i in 0..<elf.segmentCount where elf.segments[i].executable {
            let s = elf.segments[i]
            out.append(LoadedCode(base: s.vaddr &+ delta, size: s.memsz, offset: s.offset, name: path))
        }
        return out
    }

    /// Maps its segments into `domain`, once linked, each with its own
    /// access and through a handle that allows no more, so the program can
    /// never make its data executable or its code writable; its RELRO then
    /// read only.
    func map(into domain: UInt64) throws(LoadFailure) {
        for i in 0..<elf.segmentCount {
            let s = elf.segments[i], length = ElfImage.wholePages(s.memsz), at = s.vaddr &+ delta
            guard length > 0 else { continue }
            var prot: UInt64 = 0, rights = Rights(0)
            if s.readable { prot |= Prot.read; rights = rights | .mapRead }
            if s.writable { prot |= Prot.write; rights = rights | .mapWrite }
            if s.executable { prot |= Prot.exec }
            let from: UInt64, offset: UInt64, pages = length / ElfImage.pageSize
            var limited: UInt64 = 0
            defer { if limited != 0 { close(raw: limited) } }
            switch try SharedCode.pages(name, elf, i) {
            case .code(let start):
                (from, offset) = (code, start)
                shared.counts.mappedPages += pages
            case .file:
                (from, offset) = (shared.image, file + s.offset)
                shared.counts.filePages += pages
            case .own:
                let copy = sys(Call.capCopy, own, rights.bits)
                guard copy.status == 0 else { throw LoadFailure("\(name): can't share a segment", Status(raw: copy.status)) }
                limited = copy.r1
                (from, offset) = (limited, s.vaddr - elf.ownStart)
            }
            let status = sys(Call.vmMap, domain, from, offset, length, at, prot).status
            guard status == 0 else { throw LoadFailure("\(name): can't map a segment", Status(raw: status)) }
        }
        if code != 0 { shared.counts.mappings += 1 }
        if let relro = elf.relro {
            let status = sys(Call.vmProtect, domain, relro.start &+ delta, relro.end - relro.start, Prot.read).status
            guard status == 0 else { throw LoadFailure("\(name): can't protect its RELRO", Status(raw: status)) }
        }
    }

    /// Lets go of the view and of the process's own Memory, which the new
    /// domain's mappings keep.
    func done() {
        Self.unmap(pieces[...], at: view)
        if own != 0 { close(raw: own) }
    }
}
