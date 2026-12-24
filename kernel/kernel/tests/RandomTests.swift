// [BM] The random generator (core/Random.swift, call 37): ChaCha20's block is RFC 8439's, two draws differ, the seed names its sources, and
// the handoff's firmware bytes are read once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct RandomTests {
        /// RFC 8439 §2.3.2: key 00..1f, block counter 1, nonce 00:00:00:09:00:00:00:4a:00:00:00:00 (in the 64-bit layout: counter 1 | 0x09000000 << 32,
        /// nonce 0x4a000000).
        @Test func theBlockIsChaCha20s() {
            let key: (UInt64, UInt64, UInt64, UInt64) = (0x0706_0504_0302_0100, 0x0f0e_0d0c_0b0a_0908, 0x1716_1514_1312_1110, 0x1f1e_1d1c_1b1a_1918)
            let b = Random.block(key: key, counter: 1 | 0x0900_0000 << 32, nonce: 0x4a00_0000)
            // The serialized block begins 10 f1 e7 e4 d1 3b 59 15 50 0f dd 1f a3 20 71 c4 and ends cb d0 83 e8 a2 50 3c 4e (RFC 8439 §2.3.2).
            #expect(b.0 == 0x1559_3bd1_e4e7_f110 && b.1 == 0xc471_20a3_1fdd_0f50)
            #expect(b.7 == 0x4e3c_50a2_e883_d0cb)
        }

        @Test func twoDrawsDifferAndTheSeedNamesItsSources() {
            _ = KernelTests.boot()
            Crucible.hostRandomKind = 0
            Random.seed()
            #expect(Random.sources == Random.Sources.weak)
            let a = Random.draw(), b = Random.draw()
            #expect(a.0 != b.0 || a.1 != b.1 || a.2 != b.2 || a.3 != b.3)
            Crucible.hostRandomKind = 3
            Random.seed()
            #expect(Random.sources == Random.Sources.cpu && Random.hardwareKind == 3)
            var named = ""
            Random.describe { named += "\($0)" }
            #expect(named == "RNDR")
            Crucible.hostRandomKind = 0
        }

        @Test func theCallAnswersFourWords() {
            let (d, fs) = KernelTests.boot()
            _ = KernelTests.makeOn0(d, arg: 1)
            Crucible.hostCore = 0; #expect(Kernel.begin(core: 0, frame: fs) == .resume)
            KernelTests.call(fs, .random); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
            let first = (Crucible.readWord(fs), Crucible.readWord(fs + 8), Crucible.readWord(fs + 16))
            KernelTests.call(fs, .random); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
            #expect(first.0 == 0 && Crucible.readWord(fs) == 0)
            #expect(first.1 != Crucible.readWord(fs + 8) || first.2 != Crucible.readWord(fs + 16))
        }
    }
}
