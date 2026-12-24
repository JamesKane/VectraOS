// [BM] Warm boot, the part every machine shares: a caller's kernel image, bootfs and command line are copied into frames of their own, checked, and
// described to the machine's last step (the Crucible's `firmware(3)`), which stops the other cores and jumps to the new image. Everything that can fail
// fails here, before anything stops. The new kernel takes the running one's place (`Crucible.ramBase`): a static PIE is relocated for it in the staged
// copy, and each segment is then copied over the running kernel by code the machine's step puts in the layout's first 64 KiB.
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
        // None of these is in the layout, which the segments will be copied over: no free frame is.
        guard let control = room(1) else { return (.noMemory, 0) }
        var staged = false
        defer { if !staged { FrameTable.free(control) } }
        guard let image = room(kernelPages) else { return (.noMemory, 0) }
        defer { if !staged { var j: UInt64 = 0; while j < kernelPages { FrameTable.free(image + j * page); j += 1 } } }
        guard let bootfs = room(bootfsPages) else { return (.noMemory, 0) }
        defer { if !staged { var j: UInt64 = 0; while j < bootfsPages { FrameTable.free(bootfs + j * page); j += 1 } } }
        guard UserMemory.copyOut(domain, kernelVA, bytes: kernelBytes, to: image) else { return (.invalid, 0) }
        guard UserMemory.copyOut(domain, bootfsVA, bytes: bootfsBytes, to: bootfs) else { return (.invalid, 0) }
        guard let laid = lay(image, size: kernelSize, segments: control + segmentsAt * 8) else { return (.invalid, 0) }
        let count = laid.count, entry = laid.entry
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
        if let clock = SupportPage.utc() { Crucible.writeWord(base + 42 * 8, clock.seconds); Crucible.writeWord(base + 43 * 8, clock.counter) }
        Crucible.writeWord(base + 44 * 8, Crucible.readWord(base + 44 * 8) &+ 1)
        Random.handOn()                                                    // words 50 to 55: the next kernel's seed, drawn here
        staged = true
        return (.ok, control)
    }

    /// `pages` free frames in a row: past the kernel where there are such, or else before it (a kernel near the end of RAM has little after it), but
    /// never in the first 16 MiB, where the next kernel may need a page of its own (amd64's other cores start there).
    static func room(_ pages: UInt64) -> UInt64? {
        FrameTable.allocRun(pages, above: Crucible.ramBase + Handoff.layoutBytes) ?? FrameTable.allocRun(pages, above: 16 << 20)
    }

    /// The kernel ELF of `size` bytes staged at `image`, checked and made ready for this kernel's place: 64-bit, little-endian, its loadable segments
    /// inside the layout, above the handoff and below the panic record. A static PIE is relocated in the staged copy, a fixed-address one (ET_EXEC) has to
    /// be linked for this very place. Each segment's four words (destination, source, file bytes, memory bytes) go to `segments`, and nil refuses it: what
    /// was written until then is in frames the caller drops.
    static func lay(_ image: UInt64, size: UInt64, segments: UInt64) -> (count: UInt64, entry: UInt64)? {
        let ram = Crucible.ramBase, highest: UInt64 = 1 << 48                              // no address or offset above it is added to another
        guard size >= 64, rd32(image) == 0x464c_457f, rd16(image + 4) == 0x0102 else { return nil }
        let type = rd16(image + 16), entry = Crucible.readWord(image + 24), phoff = Crucible.readWord(image + 32)
        let phentsize = rd16(image + 54), phnum = rd16(image + 56)
        guard type == 2 || type == 3, phentsize == 56, phnum > 0, phnum <= 64, phoff & 7 == 0, phoff < highest, phoff + phnum * 56 <= size else { return nil }
        var count: UInt64 = 0, moved: UInt64 = 0, dynamic: UInt64 = 0, dynamicBytes: UInt64 = 0, entryInside = false
        var p: UInt64 = 0
        while p < phnum {
            let ph = image + phoff + p * 56
            p += 1
            let kind = rd32(ph)
            guard kind == 1 || kind == 2 else { continue }                                 // PT_LOAD, PT_DYNAMIC
            let offset = Crucible.readWord(ph + 8), vaddr = Crucible.readWord(ph + 16)
            let filesz = Crucible.readWord(ph + 32), memsz = Crucible.readWord(ph + 40)
            guard filesz <= memsz, memsz < 1 << 30, offset <= size, filesz <= size - offset, vaddr < highest, vaddr & 7 == 0, offset & 7 == 0 else { return nil }
            if kind == 2 { dynamic = offset; dynamicBytes = filesz; continue }
            if count == 0 {                                                                // the first segment is the image's start, 0x80000 into the layout it is linked for
                guard vaddr >= 0x80000, (vaddr - 0x80000) & 0x1f_ffff == 0 else { return nil }
                moved = ram &- (vaddr - 0x80000)
                guard type == 3 || moved == 0 else { return nil }
            }
            let to = vaddr &+ moved
            guard count < maxSegments, to >= ram + 0x80000, to < ram + 0x7f_0000, to + memsz <= ram + 0x7f_0000 else { return nil }
            if entry >= vaddr, entry < vaddr + memsz { entryInside = true }
            let at = segments + count * 32
            Crucible.writeWord(at, to); Crucible.writeWord(at + 8, image + offset); Crucible.writeWord(at + 16, filesz); Crucible.writeWord(at + 24, memsz)
            count += 1
        }
        guard count > 0, entryInside else { return nil }
        guard type == 2 || relocate(image + dynamic, dynamicBytes, segments: segments, count: count, moved: moved) else { return nil }
        return (count, entry &+ moved)
    }

    /// Applies a static PIE's relocations to its staged copy: each must be RELATIVE (the word at its target becomes its addend, moved) with its target
    /// in the bytes the file holds of a segment. `dynamic` is its dynamic section, whose other tables of relocations must be empty.
    private static func relocate(_ dynamic: UInt64, _ bytes: UInt64, segments: UInt64, count: UInt64, moved: UInt64) -> Bool {
        // Where the staged copy holds `length` bytes at link address `at`, all of them the file's.
        func staged(_ at: UInt64, _ length: UInt64) -> UInt64? {
            var i: UInt64 = 0
            while i < count {
                let s = segments + i * 32
                let from = Crucible.readWord(s) &- moved, filesz = Crucible.readWord(s + 16)
                if at >= from, at - from <= filesz, length <= filesz - (at - from) { return Crucible.readWord(s + 8) + (at - from) }
                i += 1
            }
            return nil
        }
        var table: UInt64 = 0, tableBytes: UInt64 = 0, each: UInt64 = 24
        var d: UInt64 = 0
        while d + 16 <= bytes {
            let tag = Crucible.readWord(dynamic + d), value = Crucible.readWord(dynamic + d + 8)
            d += 16
            switch tag {
            case 0: d = bytes                                                              // DT_NULL: the end
            case 7: table = value                                                          // DT_RELA, DT_RELASZ, DT_RELAENT
            case 8: tableBytes = value
            case 9: each = value
            case 2, 18, 35: if value != 0 { return false }                                 // DT_PLTRELSZ, DT_RELSZ, DT_RELRSZ
            default: break
            }
        }
        if tableBytes == 0 { return true }
        guard each == 24, tableBytes % 24 == 0, table & 7 == 0, let first = staged(table, tableBytes) else { return false }
        var r = first
        while r < first + tableBytes {
            let target = Crucible.readWord(r), info = Crucible.readWord(r + 8), addend = Crucible.readWord(r + 16)
            r += 24
            guard info == Crucible.relativeRelocation, target & 7 == 0, let word = staged(target, 8) else { return false }
            Crucible.writeWord(word, addend &+ moved)
        }
        return true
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
