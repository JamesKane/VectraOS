// SPDX-License-Identifier: BSD-3-Clause

import CroiAbi
import Sys

/// This program's own stamp of the kernel's interface (system/sys/floor/entry/stamp.S), which programs without the floor have too.
@_extern(c, "td_abi_stamp") func ownInterface() -> UInt64

// The record a program's runtime reads of the objects it was linked with
// (linkmap(6)), and the notes that say which build of each library an
// object was linked against.

extension Program {
    /// The record of the set (croi_link_map_t, then a croi_link_object_t
    /// each, then the names), its name pointers as offsets into it until
    /// `rebase` places it.
    static func handover(_ set: LinkSet, _ images: [Image]) -> [UInt8] {
        var words: [UInt64] = [UInt64(CROI_LINK_MAP_MAGIC), UInt64(CROI_LINK_MAP_VERSION), UInt64(set.members.count),
                               UInt64(set.threadArea.align), UInt64(set.threadArea.below), UInt64(set.threadArea.above)]
        let headerWords = MemoryLayout<croi_link_map_t>.size / 8, objectWords = MemoryLayout<croi_link_object_t>.size / 8
        var names: [UInt8] = []
        let namesAt = 8 * (headerWords + objectWords * set.members.count)
        var rank = [Int](repeating: 0, count: set.members.count)
        for (r, i) in set.initOrder().enumerated() { rank[i] = r }
        for (k, (m, o)) in zip(set.members, images).enumerated() {
            let t = m.tls
            let start = words.count
            words += [o.delta, o.phdr, o.phnum, UInt64(m.object.bias) &+ (o.elf.dynamic ?? 0),
                      UInt64(namesAt + names.count),
                      UInt64(t?.image ?? 0), UInt64(t?.fileSize ?? 0), UInt64(t?.size ?? 0),
                      UInt64(bitPattern: Int64(t == nil ? 0 : m.threadOffset)),
                      UInt64(m.object.initFunction ?? 0), UInt64(m.object.initArray.address),
                      UInt64(m.object.initArray.count), UInt64(rank[k])]
            precondition(words.count - start == objectWords)
            names += Array(m.name.utf8) + [0]
        }
        var bytes: [UInt8] = []
        for w in words { for i in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: w >> UInt64(8 * i))) } }
        return bytes + names
    }

    /// Makes the record's name offsets addresses, for a record at `at`.
    static func rebase(_ record: inout [UInt8], to at: UInt) {
        func word(_ i: Int) -> UInt64 {
            var w: UInt64 = 0
            for b in 0..<8 { w |= UInt64(record[8 * i + b]) << UInt64(8 * b) }
            return w
        }
        let headerWords = MemoryLayout<croi_link_map_t>.size / 8, objectWords = MemoryLayout<croi_link_object_t>.size / 8
        for o in 0..<Int(word(2)) {
            let i = headerWords + o * objectWords + 4  // name
            let w = word(i) &+ UInt64(at)
            for b in 0..<8 { record[8 * i + b] = UInt8(truncatingIfNeeded: w >> UInt64(8 * b)) }
        }
    }

    /// The GNU build ID of the object whose first bytes are `head`; empty if it has none there.
    public static func buildID(_ head: [UInt8]) -> [UInt8] { notes(head.span.bytes).buildID }

    /// An object's GNU build ID (NT_GNU_BUILD_ID), and the libraries it was
    /// linked against with theirs (croi's notes, type 0x100: the build ID's
    /// length, the build ID, the soname), from its PT_NOTE segments; and the
    /// stamp of the kernel interface it was built for (athanor's, 0x101).
    struct Notes {
        var buildID: [UInt8] = []
        var interface: UInt64? = nil
        var linked: [(soname: [UInt8], buildID: [UInt8])] = []
    }

    static func notes(_ file: RawSpan) -> Notes {
        var out = Notes()
        let bad = ElfImage.Error("note")
        func u32(_ at: UInt64) -> UInt32? { try? file.elfRead(UInt32.self, at: at, else: bad) }
        func bytes(_ at: UInt64, _ n: UInt64) -> [UInt8]? {
            guard at <= UInt64(file.byteCount), n <= UInt64(file.byteCount) - at else { return nil }
            var b: [UInt8] = []
            for i in 0..<n { b.append(unsafe file.unsafeLoad(fromByteOffset: Int(at + i), as: UInt8.self)) }
            return b
        }
        guard let phoff = try? file.elfRead(UInt64.self, at: 32, else: bad),
              let size = try? file.elfRead(UInt16.self, at: 54, else: bad),
              let count = try? file.elfRead(UInt16.self, at: 56, else: bad) else { return out }
        for i in 0..<UInt64(count) {
            let ph = phoff &+ i &* UInt64(size)
            guard u32(ph) == 4, let offset = try? file.elfRead(UInt64.self, at: ph + 8, else: bad),
                  let length = try? file.elfRead(UInt64.self, at: ph + 32, else: bad) else { continue }
            var n = offset
            while n &+ 12 <= offset &+ length, let namesz = u32(n), let descsz = u32(n + 4), let type = u32(n + 8) {
                let name = n + 12, desc = name + (UInt64(namesz) + 3) & ~3
                guard let owner = bytes(name, UInt64(namesz)), let d = bytes(desc, UInt64(descsz)) else { break }
                if type == 3, owner == Array("GNU\0".utf8) { out.buildID = d }
                if type == 0x100, owner == Array("croi\0".utf8), d.count >= 4 {
                    let idLength = Int(d[0]) | Int(d[1]) << 8 | Int(d[2]) << 16 | Int(d[3]) << 24
                    if idLength <= d.count - 4 { out.linked.append((Array(d[(4 + idLength)...]), Array(d[4..<(4 + idLength)]))) }
                }
                if type == 0x101, owner == Array("athanor\0".utf8), d.count == 8 {
                    var stamp: UInt64 = 0
                    for b in 0..<8 { stamp |= UInt64(d[b]) << UInt64(8 * b) }
                    out.interface = stamp
                }
                n = desc + (UInt64(descsz) + 3) & ~3
            }
        }
        return out
    }

    /// The refusal of an object linked against another build of a library
    /// than the one loaded, the names given as bytes.
    static func stale(_ object: [UInt8], _ library: [UInt8]) -> LoadFailure {
        let o = String(decoding: object, as: UTF8.self), l = String(decoding: library, as: UTF8.self)
        return LoadFailure(o + " was linked against another build of " + l, .stale)
    }

    /// Refuses an ELF `file` that wasn't built for this program's kernel
    /// interface: a stamp that differs, or none, as another system's has.
    /// Its system calls would mean something else here.
    public static func checkInterface(_ name: String, _ file: RawSpan) throws(LoadFailure) {
        guard (try? file.elfRead(UInt32.self, at: 0, else: ElfImage.Error("magic"))) == 0x464C_457F else { return }
        if let stamp = notes(file).interface, stamp == ownInterface() { return }
        throw LoadFailure(name + " was built for another system or an older one: build it again and install it again", .stale)
    }

    static func describe(_ e: LinkError) -> String {
        switch e {
        case .badDynamic(let what): "can't link: \(what)"
        case .unsupportedRelocation(let type): "relocation type \(type) isn't supported"
        case .undefinedSymbol(let name): "undefined symbol \(name)"
        }
    }
}
