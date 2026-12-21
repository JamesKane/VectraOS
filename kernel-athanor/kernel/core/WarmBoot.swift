// [BM] Warm boot, the part every machine shares: a caller's kernel image, bootfs and command line are copied into frames of their own, checked, and
// described to the machine's last step (the Crucible's `firmware(3)`), which stops the other cores and jumps to the new image. Everything that can fail
// fails here, before anything stops. The kernel is a fixed-address executable (ET_EXEC), so there is no relocation: each segment is copied to the
// address it is linked at, over the running kernel, by code the machine's step puts in RAM's first 64 KiB.
//
// The request, in the caller's memory (8-byte words, each address 8-aligned): 0 the kernel ELF's address, 1 its size, 2 the bootfs image's address,
// 3 its size, 4 the command line's address (a NUL-less string), 5 its length. The control page this builds, for the machine's step (words):
//   0 magic, 1 segment count, 2 entry, 3 the page's own address, 4 + 4 i (destination, source, file bytes, memory bytes) of segment i,
//   64 the command line's bytes (NUL-terminated, at most `cmdlineMax`).
// The handoff is then rewritten in place: the bootfs words (10, 11), the range table (12, 13; the old bootfs freed, the new one carved out of free
// RAM), the command line (15), the clock (42, 43; as the running kernel's support page has it), the count of warm boots (44) and a random seed for the next
// kernel (50 to 55, drawn from this one's generator).

enum WarmBoot {
    static let magic: UInt64 = 0x544f_4f42_4d52_4157          // "WARMBOOT"
    static let maxSegments: UInt64 = 12
    static let segmentsAt: UInt64 = 4
    static let cmdlineAt: UInt64 = 512                          // a byte offset in the control page
    static let cmdlineMax: UInt64 = 3071
    static let kernelLimit: UInt64 = 64 << 20
    static let bootfsLimit: UInt64 = 1 << 30
    /// The range table's room: from 0x1000 above the handoff's words to 0x7e000 from RAM's start (the MCFG's allocations, words 48 and 49,
    /// take the page after it and the IORT's mappings, words 46 and 47, the last; both are kept across a warm boot).
    static let tableBytes: UInt64 = 0x7e000 - 0x11000
    static let entryBytes: UInt64 = 24

    static func rd16(_ a: UInt64) -> UInt64 { (Crucible.readWord(a & ~7) >> ((a & 7) * 8)) & 0xffff }
    static func rd32(_ a: UInt64) -> UInt64 { (Crucible.readWord(a & ~7) >> ((a & 7) * 8)) & 0xffff_ffff }

    /// The request at `header` in `domain`: staged, checked and committed (`.ok`, with the control page), or refused with nothing changed.
    static func stage(domain: UInt64, header: UInt64) -> (status: Status, control: UInt64) {
        guard let scratch = FrameTable.alloc() else { return (.noMemory, 0) }
        defer { FrameTable.free(scratch) }
        guard UserMemory.read(domain, header, words: 6, to: scratch) else { return (.invalid, 0) }
        let kernelVA = Crucible.readWord(scratch), kernelSize = Crucible.readWord(scratch + 8)
        let bootfsVA = Crucible.readWord(scratch + 16), bootfsSize = Crucible.readWord(scratch + 24)
        let cmdVA = Crucible.readWord(scratch + 32), cmdSize = Crucible.readWord(scratch + 40)
        guard kernelSize >= 64, kernelSize <= kernelLimit, bootfsSize >= 8, bootfsSize <= bootfsLimit, cmdSize <= cmdlineMax,
              Handoff.isPresent else { return (.invalid, 0) }
        let page: UInt64 = 4096
        let kernelBytes = (kernelSize + 7) & ~7, bootfsBytes = (bootfsSize + 7) & ~7
        let kernelPages = (kernelBytes + page - 1) / page, bootfsPages = (bootfsBytes + page - 1) / page
        // The bootfs and the control page go above everything the segments will be copied over; the kernel image is read, then dropped.
        let ram = Crucible.ramBase
        let ceiling = ram + 0x4000_0000
        guard let control = FrameTable.allocRun(1, above: ceiling) else { return (.noMemory, 0) }
        var staged = false
        defer { if !staged { FrameTable.free(control) } }
        guard let image = FrameTable.allocRun(kernelPages, above: ceiling) else { return (.noMemory, 0) }
        defer { if !staged { var j: UInt64 = 0; while j < kernelPages { FrameTable.free(image + j * page); j += 1 } } }
        guard let bootfs = FrameTable.allocRun(bootfsPages, above: ceiling) else { return (.noMemory, 0) }
        defer { if !staged { var j: UInt64 = 0; while j < bootfsPages { FrameTable.free(bootfs + j * page); j += 1 } } }
        guard UserMemory.copyOut(domain, kernelVA, bytes: kernelBytes, to: image) else { return (.invalid, 0) }
        guard UserMemory.copyOut(domain, bootfsVA, bytes: bootfsBytes, to: bootfs) else { return (.invalid, 0) }
        // The ELF: 64-bit, little-endian, a fixed-address executable; its loadable segments inside the kernel's own GiB, above the handoff.
        guard rd32(image) == 0x464c_457f, rd16(image + 4) == 0x0102, rd16(image + 16) == 2 else { return (.invalid, 0) }
        let entry = Crucible.readWord(image + 24), phoff = Crucible.readWord(image + 32)
        let phentsize = rd16(image + 54), phnum = rd16(image + 56)
        guard phentsize == 56, phnum > 0, phnum <= 64, phoff + phnum * 56 <= kernelSize else { return (.invalid, 0) }
        var count: UInt64 = 0
        var p: UInt64 = 0
        var entryInside = false
        while p < phnum {
            let ph = image + phoff + p * 56
            p += 1
            guard rd32(ph) == 1 else { continue }                                          // PT_LOAD
            let offset = Crucible.readWord(ph + 8), vaddr = Crucible.readWord(ph + 16)
            let filesz = Crucible.readWord(ph + 32), memsz = Crucible.readWord(ph + 40)
            guard count < maxSegments, filesz <= memsz, memsz < 1 << 30, offset <= kernelSize, filesz <= kernelSize - offset,
                  vaddr >= ram + 0x80000, vaddr + memsz <= ceiling, vaddr & 7 == 0, offset & 7 == 0 else { return (.invalid, 0) }
            if entry >= vaddr, entry < vaddr + memsz { entryInside = true }
            let at = control + segmentsAt * 8 + count * 32
            Crucible.writeWord(at, vaddr); Crucible.writeWord(at + 8, image + offset); Crucible.writeWord(at + 16, filesz); Crucible.writeWord(at + 24, memsz)
            count += 1
        }
        guard count > 0, entryInside else { return (.invalid, 0) }
        // The command line, copied byte by byte (the caller's address need not be aligned the way the words are: it is 8-aligned by the contract).
        if cmdSize > 0 {
            guard cmdVA & 7 == 0, UserMemory.copyOut(domain, cmdVA, bytes: (cmdSize + 7) & ~7, to: scratch) else { return (.invalid, 0) }
            var b: UInt64 = 0
            while b < (cmdSize + 7) / 8 { Crucible.writeWord(control + cmdlineAt + b * 8, Crucible.readWord(scratch + b * 8)); b += 1 }
            // clear what the last word held beyond the string
            var tail = cmdSize
            while tail & 7 != 0 { let w = control + cmdlineAt + (tail & ~7); Crucible.writeWord(w, Crucible.readWord(w) & ~(0xff << ((tail & 7) * 8))); tail += 1 }
        }
        // The range table: the old bootfs freed, the new one carved out of free RAM.
        guard retype(bootfs, bootfsPages * page) else { return (.noMemory, 0) }
        // Committed: nothing below fails.
        Crucible.writeWord(control, magic); Crucible.writeWord(control + 8, count); Crucible.writeWord(control + 16, entry); Crucible.writeWord(control + 24, control)
        let base = Handoff.base
        var cmdlinePut: UInt64 = 0
        if cmdSize > 0 {
            let to = base + 0x200
            var b: UInt64 = 0
            while b < (cmdSize + 8) / 8 { Crucible.writeWord(to + b * 8, Crucible.readWord(control + cmdlineAt + b * 8)); b += 1 }
            cmdlinePut = to
        }
        Crucible.writeWord(base + 15 * 8, cmdlinePut)
        Crucible.writeWord(base + 10 * 8, bootfs); Crucible.writeWord(base + 11 * 8, bootfsSize)
        if unsafe SupportPage.frame != 0 {
            Crucible.writeWord(base + 42 * 8, Crucible.readWord(unsafe SupportPage.frame + 32)); Crucible.writeWord(base + 43 * 8, Crucible.readWord(unsafe SupportPage.frame + 40))
        }
        Crucible.writeWord(base + 44 * 8, Crucible.readWord(base + 44 * 8) &+ 1)
        Random.handOn()                                                    // words 50 to 55: the next kernel's seed, drawn here
        staged = true
        return (.ok, control)
    }

    /// Makes `[at, at + size)` the range table's bootfs: the old bootfs entries become free, then the run is carved from the free entries around it.
    /// `false` (nothing changed) when the run is not wholly inside free RAM or the table has no room.
    static func retype(_ at: UInt64, _ size: UInt64) -> Bool {
        let table = Handoff.word(12), count = Handoff.word(13)
        guard table != 0, (count + 2) * entryBytes <= tableBytes else { return false }
        let end = at + size
        var i: UInt64 = 0
        var containing: UInt64 = ~0
        while i < count {
            let e = table + i * entryBytes
            let base = Crucible.readWord(e), length = Crucible.readWord(e + 8), type = Crucible.readWord(e + 16) & 0xffff_ffff
            if at >= base, end <= base + length, type == Handoff.rangeFree || type == Handoff.rangeBootfs { containing = i }
            i += 1
        }
        guard containing != ~0 else { return false }
        // Free the old bootfs entries (only the entry that holds the run may be one of them: it is split below).
        i = 0
        while i < count {
            let e = table + i * entryBytes
            if Crucible.readWord(e + 16) & 0xffff_ffff == Handoff.rangeBootfs { Crucible.writeWord(e + 16, Handoff.rangeFree) }
            i += 1
        }
        let e = table + containing * entryBytes
        let base = Crucible.readWord(e), length = Crucible.readWord(e + 8)
        let before = at - base, after = base + length - end
        let extra: UInt64 = (before > 0 ? 1 : 0) + (after > 0 ? 1 : 0)
        // make room after `containing`, then write the pieces
        var j = count
        while j > containing + 1 {
            let from = table + (j - 1) * entryBytes, to = table + (j - 1 + extra) * entryBytes
            Crucible.writeWord(to, Crucible.readWord(from)); Crucible.writeWord(to + 8, Crucible.readWord(from + 8)); Crucible.writeWord(to + 16, Crucible.readWord(from + 16))
            j -= 1
        }
        var w = containing
        func put(_ b: UInt64, _ s: UInt64, _ t: UInt64) {
            let a = table + w * entryBytes
            Crucible.writeWord(a, b); Crucible.writeWord(a + 8, s); Crucible.writeWord(a + 16, t)
            w += 1
        }
        if before > 0 { put(base, before, Handoff.rangeFree) }
        put(at, size, Handoff.rangeBootfs)
        if after > 0 { put(end, after, Handoff.rangeFree) }
        Crucible.writeWord(Handoff.base + 13 * 8, count + extra)
        return true
    }
}
