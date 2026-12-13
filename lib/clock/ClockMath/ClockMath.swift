// The monotonic clock's conversions between counter ticks and nanoseconds,
// as pure functions of their numbers, so the kernel's Clock
// (kernel/CMakeLists.txt) and the host's tests (ClockMathTests) judge the
// same code over any frequency and uptime.

/// ns = (ticks * mult) >> 32, the time page's formula (include/time.h),
/// which the vDSO computes too; and its exact inverse.
public enum ClockMath {
    /// The multiplier for a counter of `frequency` Hz (0 < frequency <
    /// 2^40): 2^32 * 10^9 / frequency, rounded down.
    public static func mult(frequency: UInt64) -> UInt64 {
        (1_000_000_000 << 32) / frequency
    }

    /// Nanoseconds after `ticks` counter ticks.
    public static func nanoseconds(ticks: UInt64, mult: UInt64) -> UInt64 {
        let product = ticks.multipliedFullWidth(by: mult)
        return product.high << 32 | product.low >> 32
    }

    /// The fewest ticks after which `nanoseconds` reads at least `ns`
    /// (saturating at .max): ceil(ns * 2^32 / mult), one division. A timer
    /// armed for it never finds its deadline still ahead. It stepped one
    /// tick at a time past the error of `mult`'s rounding before, which
    /// grows with `ns`: some 290,000 steps a day up at 3.8 GHz, interrupts
    /// masked at every hardware arm.
    public static func ticks(atNanoseconds ns: UInt64, mult: UInt64) -> UInt64 {
        let high = ns >> 32, low = ns << 32
        guard mult > 0, high < mult else { return .max }
        let (quotient, remainder) = mult.dividingFullWidth((high, low))
        guard remainder != 0 else { return quotient }
        return quotient == .max ? .max : quotient + 1
    }
}
