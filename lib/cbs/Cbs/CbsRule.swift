// The CBS wakeup rule (a deadline thread's period across a sleep), as a pure
// function of its numbers, so the kernel's scheduler (kernel/CMakeLists.txt)
// and the host's tests (CbsRuleTests) judge the same code, with times given
// rather than read from a clock.

/// What a waking deadline thread's period becomes.
public enum CbsWake: Equatable {
    /// It keeps its period and the budget left in it.
    case keep
    /// A fresh period starting at the wakeup.
    case startNow
    /// Its budget is spent within the period: the next period (or now, if
    /// that has passed too).
    case nextPeriod
}

public enum CbsRule {
    /// Keep the current period's budget only if using it before the deadline
    /// wouldn't exceed the reserved utilization (remaining / (deadline - now)
    /// <= capacity / period); a spent budget waits for its next period unless
    /// that has begun.
    public static func onWake(remaining: Int64, periodStart: UInt64, absoluteDeadline: UInt64,
                              period: UInt64, capacity: UInt64, now: UInt64) -> CbsWake {
        if remaining <= 0 {
            return now >= periodStart + period ? .startNow : .nextPeriod
        }
        if now >= absoluteDeadline
            || exceedsShare(UInt64(remaining), period, absoluteDeadline - now, capacity) {
            return .startNow
        }
        return .keep
    }

    /// a x b > c x d without overflow (a 2 s budget in a 10 s period made
    /// 2e19, past UInt64).
    public static func exceedsShare(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> Bool {
        let left = a.multipliedFullWidth(by: b), right = c.multipliedFullWidth(by: d)
        return left.high != right.high ? left.high > right.high : left.low > right.low
    }
}
