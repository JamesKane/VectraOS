import Testing
@testable import Cbs

/// The CBS wakeup rule with given times: what the interrupt suite's handoff
/// test could only judge by the host's clock.
@Suite struct CbsRuleTests {
    // 2 ms of budget every 10 s (the handoff test's profile), period starting at 1 s.
    let start: UInt64 = 1_000_000_000, period: UInt64 = 10_000_000_000, capacity: UInt64 = 2_000_000
    var deadline: UInt64 { start + period }

    @Test func aWakeupWithinTheShareKeepsThePeriod() {
        // 1.5 ms left: kept while 1.5 ms x 10 s <= (deadline - now) x 2 ms, until 2.5 s in.
        #expect(CbsRule.onWake(remaining: 1_500_000, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: start + 1_000_000_000) == .keep)
        #expect(CbsRule.onWake(remaining: 1_500_000, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: start + 2_500_000_000) == .keep)
    }

    @Test func aLaterWakeupStartsAFreshPeriod() {
        #expect(CbsRule.onWake(remaining: 1_500_000, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: start + 2_500_000_001) == .startNow)
        #expect(CbsRule.onWake(remaining: 1_500_000, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: deadline) == .startNow)
    }

    @Test func aSpentBudgetWaitsForTheNextPeriod() {
        #expect(CbsRule.onWake(remaining: 0, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: start + 5_000_000_000) == .nextPeriod)
        #expect(CbsRule.onWake(remaining: -300, periodStart: start, absoluteDeadline: deadline,
                               period: period, capacity: capacity, now: start + period) == .startNow)
    }

    @Test func theShareDoesNotOverflow() {
        // 2 s x 10 s is 2e19 ns², past UInt64.
        #expect(!CbsRule.exceedsShare(2_000_000_000, 10_000_000_000, 10_000_000_000, 2_000_000_000))
        #expect(CbsRule.exceedsShare(2_000_000_001, 10_000_000_000, 10_000_000_000, 2_000_000_000))
    }
}
