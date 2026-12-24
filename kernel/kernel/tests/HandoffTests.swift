// [BM] The core's handoff reader on the development host (K.5), through the host Crucible: handoffs built by hand,
// including ones the kernel must call wrong. The same core files run in the kernel image with the arm64 Crucible.
import Testing
@testable import AthanorCore

extension Core {
@Suite struct HandoffTests {
    static let ram: UInt64 = 0x4000_0000
    static let table = ram + 0x11000
    static let cmdline = ram + 0x10100
    static let bootfs = ram + 0x8000_0000          // the third GiB
    static let gib: UInt64 = 0x4000_0000

    /// A handoff as the loader writes it: the kernel's layout and the RAM after it in its GiB, bootfs's range, free RAM above and a range a hole splits.
    /// `kernelBytes` below a GiB leaves the rest of the layout to a free range: free RAM inside the kernel's layout, in order.
    static func build(kernelBytes: UInt64 = gib, command: String = "a=1 b=22",
                      bootfsWords: [UInt64] = [0xaaaa_bbbb_cccc_dddd, 3, 5, 0xffff_ffff_ffff_ffff], magic: UInt64 = Handoff.magic) {
        Crucible.reset()
        func put(_ i: UInt64, _ v: UInt64) { Crucible.write(Handoff.base + i * 8, v) }
        put(0, magic)
        put(10, bootfs); put(11, UInt64(bootfsWords.count) * 8); put(12, table); put(13, kernelBytes == gib ? 4 : 5)
        put(14, 0x1_bcb4_3018); put(15, cmdline)
        var ranges: [(UInt64, UInt64, UInt64)] = [(ram, kernelBytes, Handoff.rangeKernel)]
        if kernelBytes < gib { ranges.append((ram + kernelBytes, gib - kernelBytes, Handoff.rangeFree)) }
        ranges += [(bootfs, 0x1000, Handoff.rangeBootfs), (bootfs + 0x10_0000, 0x10_0000, Handoff.rangeFree),
                   (ram + 3 * gib, 5 * gib, Handoff.rangeFree)]
        for (n, r) in ranges.enumerated() {
            let at = table + UInt64(n) * 24
            Crucible.write(at, r.0); Crucible.write(at + 8, r.1); Crucible.write(at + 16, r.2);
        }
        for (n, w) in bootfsWords.enumerated() { Crucible.write(bootfs + UInt64(n) * 8, w) }
        // The command line, NUL-terminated, packed little-endian into words (the string is not a whole number of words).
        var bytes = Array(command.utf8); bytes.append(0)
        while bytes.count % 8 != 0 { bytes.append(0) }
        for w in 0..<bytes.count / 8 {
            var v: UInt64 = 0
            for b in 0..<8 { v |= UInt64(bytes[w * 8 + b]) << UInt64(8 * b) }
            Crucible.write(cmdline + UInt64(w) * 8, v)
        }
    }

    @Test func readsWhatTheLoaderWrote() throws {
        Self.build()
        let h = try #require(HandoffSummary.read())
        #expect(h.layoutAgrees)
        #expect(h.freeRanges == 2)
        #expect(h.freeBytes == 0x10_0000 + 5 * Self.gib)
        #expect(h.tableCount == 4)
        #expect(h.hasBootfs && h.bootfsRanged)
        #expect(h.bootfsSize == 32 && h.bootfsHead == 0xcccc_dddd)
        #expect(h.bootfsSum == 0xaaaa_bbbb_cccc_dddd &+ 3 &+ 5 &+ 0xffff_ffff_ffff_ffff)
        #expect(h.rsdp == 0x1_bcb4_3018)
        #expect(h.cmdlineLength == 8)
        #expect(unsafe Crucible.strayReads == 0)
    }

    @Test func theCommandLineIsReadByteByByte() throws {
        Self.build(command: "athanor.test=handoff athanor.answer=42")
        let h = try #require(HandoffSummary.read())
        #expect(h.cmdlineLength == 38)
        var text = ""
        for i in 0..<h.cmdlineLength { text.append(Character(UnicodeScalar(HandoffSummary.byte(h.cmdline + i)))) }
        #expect(text == "athanor.test=handoff athanor.answer=42")
    }

    @Test func noMagicIsNoHandoff() {
        Self.build(magic: 0)
        #expect(HandoffSummary.read() == nil)
    }

    // The controls: the check says "ok" only for a handoff that agrees, so it must say otherwise for ones that do not.
    @Test func freeRamOverlappingTheKernelsLayoutDisagrees() throws {
        Self.build(kernelBytes: Handoff.layoutBytes - 0x10_0000)
        #expect(try #require(HandoffSummary.read()).layoutAgrees == false)
    }

    @Test func aTableOutOfOrderDisagrees() throws {
        Self.build()
        Crucible.write(Self.table + 3 * 24, Self.ram)        // the fourth range now starts below the one before it
        #expect(try #require(HandoffSummary.read()).layoutAgrees == false)
    }

    @Test func bootfsOutsideEveryRangeIsSaid() throws {
        Self.build()
        Crucible.write(Handoff.base + 10 * 8, Self.bootfs + 0x4000)   // moved past its 4 KiB range
        let h = try #require(HandoffSummary.read())
        #expect(h.bootfsRanged == false)
    }
}
}
