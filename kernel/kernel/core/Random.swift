// [BM] Random bytes for programs (call 37 `random`): a ChaCha20 generator (RFC 8439's block function, the original 64-bit counter and
// nonce) keyed once at boot from every source the machine has, and given fresh hardware entropy on every call where it has some.
//   SEED (once, before the first program): the key is the XOR of the firmware's EFI_RNG_PROTOCOL bytes (32, through the loader's handoff,
//   words 50 to 55; a warm boot's are the previous kernel's draw), four words of the CPU's own source (amd64 RDSEED, else RDRAND; arm64
//   RNDR where FEAT_RNG is present), and the counter; then whitened by one block. The handoff's words are cleared once read. With neither
//   firmware nor CPU source the counter alone keys it: WEAK, and the boot says so.
//   A DRAW is one block at the next counter (one atomic add: no lock, no two draws alike) with the nonce a fresh hardware word (0 without a
//   source): 32 bytes, four registers. Bounded: one block, one instruction.
// State: 64 bytes the Crucible keeps outside every frame (`randomState`), so Kernel.boot's restarts in the boot checks keep it: words 0 to 3
// the key, 4 the counter, 5 the sources (`Sources`) and the hardware kind << 8, 6 seeded.
// Not built: reseeding from hardware later than boot (each draw's nonce stands in), and fast key erasure (the key is kept for the boot).

enum Random {
    /// What keyed the generator: bit 0 the CPU's instruction, 1 the firmware's EFI_RNG_PROTOCOL, 2 the previous kernel (a warm boot), 3 the
    /// counter alone (weak).
    enum Sources { static let cpu: UInt64 = 1, firmware: UInt64 = 2, previous: UInt64 = 4, weak: UInt64 = 8 }
    /// The handoff's words: 50 to 53 the bytes, 54 how many (0 or 32), 55 who drew them (1 the loader from EFI_RNG_PROTOCOL, 2 the previous kernel).
    static let handoffWord: UInt64 = 50

    private static var state: UInt64 { Crucible.randomState }
    static var sources: UInt64 { Crucible.readWord(state + 40) & 0xff }
    static var hardwareKind: UInt64 { Crucible.readWord(state + 40) >> 8 }
    static var seeded: Bool { Crucible.readWord(state + 48) != 0 }

    /// Keys the generator from what the machine has (see above). Once, on the boot core, before any other core or program runs.
    static func seed() {
        var k0: UInt64 = 0, k1: UInt64 = 0, k2: UInt64 = 0, k3: UInt64 = 0
        var src: UInt64 = 0
        if Handoff.isPresent, Handoff.word(handoffWord + 4) == 32 {
            k0 ^= Handoff.word(handoffWord); k1 ^= Handoff.word(handoffWord + 1); k2 ^= Handoff.word(handoffWord + 2); k3 ^= Handoff.word(handoffWord + 3)
            src |= Handoff.word(handoffWord + 5) == 2 ? Sources.previous : Sources.firmware
        }
        if Handoff.isPresent { var w: UInt64 = 0; while w < 6 { Crucible.writeWord(Handoff.base + (handoffWord + w) * 8, 0); w += 1 } }   // read once
        if let a = Crucible.hardwareRandom(), let b = Crucible.hardwareRandom(), let c = Crucible.hardwareRandom(), let d = Crucible.hardwareRandom() {
            k0 ^= a; k1 ^= b; k2 ^= c; k3 ^= d; src |= Sources.cpu
        }
        if src == 0 { src = Sources.weak }
        k0 ^= Crucible.nanoseconds()                                      // the counter: all a weak seed has, and harmless with the rest
        let out = block(key: (k0, k1, k2, k3), counter: 0, nonce: 0x5345_4544)    // whitened: the key is no source's bytes as they were
        Crucible.writeWord(state, out.0); Crucible.writeWord(state + 8, out.1); Crucible.writeWord(state + 16, out.2); Crucible.writeWord(state + 24, out.3)
        Crucible.writeWord(state + 32, 1)
        Crucible.writeWord(state + 40, src | (src & Sources.cpu != 0 ? Crucible.hardwareRandomKind : 0) << 8)
        Crucible.writeWord(state + 48, 1)
    }

    /// 32 random bytes as four words: one block at the next counter, its nonce a fresh hardware word.
    static func draw() -> (UInt64, UInt64, UInt64, UInt64) {
        if !seeded { seed() }
        let n = unsafe CoreWorld.fetchAdd(Crucible.pointer(state + 32), 1, .relaxed)
        let key = (Crucible.readWord(state), Crucible.readWord(state + 8), Crucible.readWord(state + 16), Crucible.readWord(state + 24))
        let out = block(key: key, counter: n, nonce: Crucible.hardwareRandom() ?? 0)
        return (out.0, out.1, out.2, out.3)
    }

    /// What the boot prints once: the sources, by name.
    static func describe(_ put: (StaticString) -> Void) {
        let s = sources
        guard s & Sources.weak == 0 else { put("the counter alone (weak: no CPU instruction and no EFI_RNG_PROTOCOL)"); return }
        var first = true
        if s & Sources.cpu != 0 {
            switch hardwareKind { case 1: put("RDSEED"); case 2: put("RDRAND"); default: put("RNDR") }
            first = false
        }
        if s & Sources.firmware != 0 { if !first { put(" and ") }; put("EFI_RNG_PROTOCOL"); first = false }
        if s & Sources.previous != 0 { if !first { put(" and ") }; put("the previous kernel") }
    }

    /// The previous kernel's gift to the next (a warm boot): 32 bytes into the handoff, marked as its own.
    static func handOn() {
        let r = draw()
        let b = Handoff.base + handoffWord * 8
        Crucible.writeWord(b, r.0); Crucible.writeWord(b + 8, r.1); Crucible.writeWord(b + 16, r.2); Crucible.writeWord(b + 24, r.3)
        Crucible.writeWord(b + 32, 32); Crucible.writeWord(b + 40, 2)
    }

    // MARK: ChaCha20's block (RFC 8439 §2.3), with the original 64-bit block counter (words 12, 13) and 64-bit nonce (14, 15)

    @inline(__always) private static func rotl(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }
    @inline(__always) private static func quarter(_ s: inout InlineArray<16, UInt32>, _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
        s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 16)
        s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 12)
        s[a] = s[a] &+ s[b]; s[d] = rotl(s[d] ^ s[a], 8)
        s[c] = s[c] &+ s[d]; s[b] = rotl(s[b] ^ s[c], 7)
    }

    /// The block's 16 words, as eight little-endian 64-bit words (word i is bytes 8i to 8i + 7 of the key stream).
    static func block(key: (UInt64, UInt64, UInt64, UInt64), counter: UInt64, nonce: UInt64)
        -> (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) {
        var input = InlineArray<16, UInt32>(repeating: 0)
        input[0] = 0x6170_7865; input[1] = 0x3320_646e; input[2] = 0x7962_2d32; input[3] = 0x6b20_6574
        input[4] = UInt32(truncatingIfNeeded: key.0); input[5] = UInt32(truncatingIfNeeded: key.0 >> 32)
        input[6] = UInt32(truncatingIfNeeded: key.1); input[7] = UInt32(truncatingIfNeeded: key.1 >> 32)
        input[8] = UInt32(truncatingIfNeeded: key.2); input[9] = UInt32(truncatingIfNeeded: key.2 >> 32)
        input[10] = UInt32(truncatingIfNeeded: key.3); input[11] = UInt32(truncatingIfNeeded: key.3 >> 32)
        input[12] = UInt32(truncatingIfNeeded: counter); input[13] = UInt32(truncatingIfNeeded: counter >> 32)
        input[14] = UInt32(truncatingIfNeeded: nonce); input[15] = UInt32(truncatingIfNeeded: nonce >> 32)
        var s = input
        var round = 0
        while round < 10 {
            quarter(&s, 0, 4, 8, 12); quarter(&s, 1, 5, 9, 13); quarter(&s, 2, 6, 10, 14); quarter(&s, 3, 7, 11, 15)
            quarter(&s, 0, 5, 10, 15); quarter(&s, 1, 6, 11, 12); quarter(&s, 2, 7, 8, 13); quarter(&s, 3, 4, 9, 14)
            round += 1
        }
        var i = 0
        while i < 16 { s[i] = s[i] &+ input[i]; i += 1 }
        return (UInt64(s[0]) | UInt64(s[1]) << 32, UInt64(s[2]) | UInt64(s[3]) << 32, UInt64(s[4]) | UInt64(s[5]) << 32, UInt64(s[6]) | UInt64(s[7]) << 32,
                UInt64(s[8]) | UInt64(s[9]) << 32, UInt64(s[10]) | UInt64(s[11]) << 32, UInt64(s[12]) | UInt64(s[13]) << 32, UInt64(s[14]) | UInt64(s[15]) << 32)
    }
}
