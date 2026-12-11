import Testing
@testable import ClockMath

/// The clock's inverse over odd frequencies and long uptimes: the first
/// tick at or after a time, so a timer armed for it is never early, and
/// not a tick later than that.
@Suite struct ClockMathTests {
    /// Counters seen or plausible: Apple silicon's 24 MHz, rv64's 10 MHz,
    /// QEMU arm64's 62.5 MHz, the Sky1's 1 GHz, TSCs of odd kHz.
    let frequencies: [UInt64] = [1, 3, 10_000_000, 19_200_000, 24_000_000, 62_500_000, 1_000_000_000,
                                 2_995_200_000, 3_000_000_000, 3_792_874_000, 4_192_017_000, (1 << 40) - 1]

    /// Times out to a decade, and the edges of 2^32.
    var times: [UInt64] {
        var times: [UInt64] = [0, 1, 2, 999, 1_000_000_000, (1 << 32) - 1, 1 << 32, (1 << 32) + 1]
        let day: UInt64 = 86_400_000_000_000
        for days in [1, 7, 30, 365, 3653] as [UInt64] {
            times += [days * day - 1, days * day, days * day + 12_345]
        }
        return times
    }

    @Test func theFirstTickAtOrAfterATime() {
        for frequency in frequencies {
            let mult = ClockMath.mult(frequency: frequency)
            for ns in times {
                let ticks = ClockMath.ticks(atNanoseconds: ns, mult: mult)
                guard ticks != .max else {
                    // Past 64 bits of ticks (2^40 Hz wraps in 194 days).
                    #expect(ns >> 32 >= mult, "saturated only past 64 bits: \(frequency) Hz, \(ns) ns")
                    continue
                }
                #expect(ClockMath.nanoseconds(ticks: ticks, mult: mult) >= ns, "never early: \(frequency) Hz, \(ns) ns")
                if ticks > 0 {
                    #expect(ClockMath.nanoseconds(ticks: ticks - 1, mult: mult) < ns,
                            "not a tick late: \(frequency) Hz, \(ns) ns")
                }
            }
        }
    }

    @Test func farTimesSaturate() {
        // 2^64 ns is 5.5e19 ticks at 3 GHz, past 64 bits; at 24 MHz it fits.
        #expect(ClockMath.ticks(atNanoseconds: .max, mult: ClockMath.mult(frequency: 3_000_000_000)) == .max)
        #expect(ClockMath.ticks(atNanoseconds: .max, mult: ClockMath.mult(frequency: 24_000_000)) < .max)
        #expect(ClockMath.ticks(atNanoseconds: 5, mult: 0) == .max)
    }
}
