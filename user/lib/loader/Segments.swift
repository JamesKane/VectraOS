// SPDX-License-Identifier: BSD-3-Clause

import Sys

/// Why a program couldn't be loaded: a message naming the object, and the
/// status to return.
public struct LoadFailure: Error {
    public let message: String
    public let status: Status

    init(_ message: String, _ status: Status = .invalid) {
        self.message = message
        self.status = status
    }
}

/// One object (the program or a library) as it is loaded: a Memory of its
/// whole image, mapped readable and writable here (the view) while the set
/// is linked, then segment by segment in the new domain. Every process has
/// pages of its own for all of it: bootfs's Memory may not be mapped
/// executable, so its pages can't be a library's code.
struct Image {
    let name: String
    let elf: ElfImage
    /// Where its lowest segment goes in the new domain.
    let runs: UInt64
    let memory: UInt64
    let view: UInt64
    /// Where its program headers run, and how many there are.
    let phdr: UInt64, phnum: UInt64

    /// What its link-time addresses are moved by, there and here.
    var delta: UInt64 { runs &- elf.base }
    var viewDelta: UInt64 { view &- elf.base }

    /// The image of `elf`, whose file is `file`, to run at `runs`: its
    /// segments' bytes copied, the rest zero.
    init(_ name: String, _ elf: ElfImage, file: RawSpan, runs: UInt64) throws(LoadFailure) {
        self.name = name
        self.elf = elf
        self.runs = runs
        // Pages made when touched; one Memory for code and data, so it is
        // made executable, and each mapping's handle takes that right away
        // where the segment isn't code.
        let made = sys(Call.memCreate, elf.size / ElfImage.pageSize, 2)
        guard made.status == 0 else { throw LoadFailure("\(name): no memory for it", Status(raw: made.status)) }
        let mapped = sys(Call.vmMap, Process.own, made.r1, 0, elf.size, 0, Prot.read | Prot.write)
        guard mapped.status == 0 else {
            close(raw: made.r1)
            throw LoadFailure("\(name): can't map it to link", Status(raw: mapped.status))
        }
        memory = made.r1
        view = mapped.r1
        let bad = ElfImage.Error("header")
        let phoff = (try? file.elfRead(UInt64.self, at: 32, else: bad)) ?? 0
        phnum = UInt64((try? file.elfRead(UInt16.self, at: 56, else: bad)) ?? 0)
        var headers: UInt64 = 0
        for i in 0..<elf.segmentCount {
            let s = elf.segments[i]
            if phoff >= s.offset, phoff - s.offset < s.filesz { headers = s.vaddr + (phoff - s.offset) &+ (runs &- elf.base) }
            guard s.filesz > 0 else { continue }
            // Parsing checked that the segment is in the file.
            unsafe file.withUnsafeBytes { bytes in
                unsafe UnsafeMutableRawPointer(bitPattern: UInt(mapped.r1 + (s.vaddr - elf.base)))!
                    .copyMemory(from: bytes.baseAddress! + Int(s.offset), byteCount: Int(s.filesz))
            }
        }
        phdr = headers
    }

    /// Maps its segments into `domain`, once linked: each with its own
    /// access, through a handle that allows no more, so the program can
    /// never make its data executable or its code writable; its RELRO then
    /// read only.
    func map(into domain: UInt64) throws(LoadFailure) {
        for i in 0..<elf.segmentCount {
            let s = elf.segments[i]
            let length = (s.memsz + ElfImage.pageSize - 1) & ~(ElfImage.pageSize - 1)
            guard length > 0 else { continue }
            var prot: UInt64 = 0, rights = Rights(0)
            if s.readable { prot |= Prot.read; rights = rights | .mapRead }
            if s.writable { prot |= Prot.write; rights = rights | .mapWrite }
            if s.executable { prot |= Prot.exec; rights = rights | .mapExec }
            let limited = sys(Call.capCopy, memory, rights.bits)
            guard limited.status == 0 else { throw LoadFailure("\(name): can't share a segment", Status(raw: limited.status)) }
            let at = s.vaddr &+ delta
            let mapped = sys(Call.vmMap, domain, limited.r1, s.vaddr - elf.base, length, at, prot)
            close(raw: limited.r1)
            guard mapped.status == 0, mapped.r1 == at else {
                throw LoadFailure("\(name): can't map a segment", mapped.status == 0 ? .invalid : Status(raw: mapped.status))
            }
        }
        if let relro = elf.relro {
            let status = sys(Call.vmProtect, domain, relro.start &+ delta, relro.end - relro.start, Prot.read).status
            guard status == 0 else { throw LoadFailure("\(name): can't protect its RELRO", Status(raw: status)) }
        }
    }

    /// Lets go of the view and the Memory; the new domain's mappings keep it.
    func done() {
        _ = sys(Call.vmUnmap, Process.own, view, elf.size)
        close(raw: memory)
    }
}
