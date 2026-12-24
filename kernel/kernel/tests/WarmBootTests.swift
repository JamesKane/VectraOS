// [BM] The kernel a warm boot is given: what is refused, and what a static PIE's relocation writes in the staged copy (core/WarmBoot.swift).
import Testing
@testable import AthanorCore

extension Core {
@Suite struct WarmBootTests {
    static let image: UInt64 = 0x9000_0000, segments: UInt64 = 0xa000_0020, link: UInt64 = 0x1_0000_0000
    static var ram: UInt64 { Crucible.ramBase }
    static var relative: UInt64 { Crucible.relativeRelocation }
    static let size: UInt64 = 0x4000

    /// A PIE linked at 4 GiB: text at file 0x1000, data at 0x2000 (0x800 bytes in the file, 0x3000 in memory), the relocations at 0x2400 and the dynamic
    /// section at 0x2600, both in the data.
    static func build(type: UInt64 = 3, _ relocations: [(UInt64, UInt64, UInt64)] = [], extra: [(UInt64, UInt64)] = [], link: UInt64 = link) {
        Crucible.reset()
        let text = link + 0x80000, data = link + 0x82000
        Crucible.write(image, 0x0001_0102_464c_457f)
        Crucible.write(image + 16, type | 183 << 16 | 1 << 32)
        Crucible.write(image + 24, text + 0x10)
        Crucible.write(image + 32, 64)
        Crucible.write(image + 48, 56 << 48 | 64 << 32)
        Crucible.write(image + 56, 3)
        header(0, 1, 0x1000, text, 0x800, 0x800)
        header(1, 1, 0x2000, data, 0x800, 0x3000)
        header(2, 2, 0x2600, data + 0x600, 0x100, 0x100)
        for (i, r) in relocations.enumerated() {
            let at = image + 0x2400 + UInt64(i) * 24
            Crucible.write(at, r.0); Crucible.write(at + 8, r.1); Crucible.write(at + 16, r.2)
        }
        for (i, d) in ([(7, data + 0x400), (8, UInt64(relocations.count) * 24), (9, 24)] + extra).enumerated() {
            Crucible.write(image + 0x2600 + UInt64(i) * 16, d.0); Crucible.write(image + 0x2608 + UInt64(i) * 16, d.1)
        }
    }
    static func header(_ i: UInt64, _ type: UInt64, _ offset: UInt64, _ vaddr: UInt64, _ filesz: UInt64, _ memsz: UInt64) {
        let at = image + 64 + i * 56
        Crucible.write(at, type); Crucible.write(at + 8, offset); Crucible.write(at + 16, vaddr); Crucible.write(at + 32, filesz); Crucible.write(at + 40, memsz)
    }
    static func lay() -> (count: UInt64, entry: UInt64)? { WarmBoot.lay(image, size: size, segments: segments) }

    @Test func aPieTakesThisKernelsPlace() throws {
        Self.build([(Self.link + 0x82010, Self.relative, Self.link + 0x80010), (Self.link + 0x827f8, Self.relative, Self.link + 0x84fff)])
        let laid = try #require(Self.lay())
        #expect(laid.count == 2 && laid.entry == Self.ram + 0x80010)
        #expect((0..<8).map { Crucible.readWord(Self.segments + $0 * 8) } ==
                [Self.ram + 0x80000, Self.image + 0x1000, 0x800, 0x800, Self.ram + 0x82000, Self.image + 0x2000, 0x800, 0x3000])
        #expect(Crucible.readWord(Self.image + 0x2010) == Self.ram + 0x80010)
        #expect(Crucible.readWord(Self.image + 0x27f8) == Self.ram + 0x84fff)
    }

    @Test func aFixedOneOnlyWhereItIsLinked() throws {
        Self.build(type: 2)
        #expect(Self.lay() == nil)
        Self.build(type: 2, link: Self.ram)
        #expect(try #require(Self.lay()).entry == Self.ram + 0x80010)
        Self.build(type: 1, link: Self.ram)
        #expect(Self.lay() == nil, "neither an executable nor a PIE")
        Self.build(type: 3, link: Self.ram)
        #expect(Self.lay() != nil, "a PIE that need not move")
    }

    @Test func aRelocationItCannotApplyIsRefused() {
        let bad: [(UInt64, UInt64, UInt64)] = [
            (Self.link + 0x82010, 257, 0),                              // another type
            (Self.link + 0x82010, Self.relative | 1 << 32, 0),          // one with a symbol
            (Self.link + 0x82014, Self.relative, 0),                    // unaligned
            (Self.link + 0x82800, Self.relative, 0),                    // past the file's bytes, in .bss
            (Self.link + 0x827fc, Self.relative, 0),
            (Self.link + 0x7fff8, Self.relative, 0),                    // before the image
            (Self.link + 0x81000, Self.relative, 0),                    // between two segments
            (0, Self.relative, 0), (.max - 7, Self.relative, 0),
        ]
        for r in bad { Self.build([(Self.link + 0x82010, Self.relative, 0), r]); #expect(Self.lay() == nil, "\(r)") }
    }

    @Test func aTableItCannotReadIsRefused() {
        let good: [(UInt64, UInt64, UInt64)] = [(Self.link + 0x82010, Self.relative, 0)]
        for extra: (UInt64, UInt64) in [(9, 16), (9, 0), (8, 23), (8, 0x10_0000), (8, .max), (7, 0), (7, Self.link + 0x82404), (2, 24), (18, 16), (35, 8)] {
            Self.build(good, extra: [extra]); #expect(Self.lay() == nil, "\(extra)")
        }
        Self.build(good, extra: [(0, 0), (9, 16)])
        #expect(Self.lay() != nil, "nothing after the end is read")
    }

    @Test func aHeaderOutsideTheLayoutOrTheFileIsRefused() {
        let text = Self.link + 0x80000, data = Self.link + 0x82000
        for (what, i, offset, vaddr, filesz, memsz) in [
            ("over the panic record", 1, 0x2000, Self.link + 0x7e_f000, 0x800, 0x2000), ("past the layout", 1, 0x2000, Self.link + 0x80_0000, 0x800, 0x800),
            ("below the image", 1, 0x2000, Self.link + 0x10000, 0x800, 0x800), ("at the top of the address space", 1, 0x2000, UInt64.max - 7, 8, 8),
            ("past the file", 1, 0x3c00, data, 0x800, 0x800), ("more in the file than in memory", 1, 0x2000, data, 0x800, 0x400),
            ("the first not at the image's start", 0, 0x1000, text + 0x1000, 0x800, 0x800), ("the first below any layout", 0, 0x1000, 0x1000, 0x800, 0x800),
        ] as [(String, UInt64, UInt64, UInt64, UInt64, UInt64)] {
            Self.build(); Self.header(i, 1, offset, vaddr, filesz, memsz); #expect(Self.lay() == nil, "\(what)")
        }
        Self.build(); Crucible.write(Self.image + 24, Self.link + 0x81000); #expect(Self.lay() == nil, "the entry is in no segment")
        Self.build(); Crucible.write(Self.image + 32, .max - 7); #expect(Self.lay() == nil, "the headers are past the file")
    }
}
}
