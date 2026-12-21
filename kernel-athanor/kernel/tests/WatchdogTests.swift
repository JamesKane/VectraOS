// [BM] The SBSA watchdog's refresh (core/Watchdog.swift): core 0 refreshes it only while every other core takes its ticks, so a core that
// stopped (a device read that never completes) is reported and then the machine resets.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct WatchdogTests {
        static let second: UInt64 = 1_000_000_000

        /// Cores that run threads inside their slices, or run none, keep the refresh going.
        @Test func coresTakingTheirTicksKeepTheRefresh() {
            let now = 100 * Self.second
            let threads: [UInt64] = [7, 8, 0, 9], ends: [UInt64] = [now + 1, now - 1, 0, now - Watchdog.lockupGrace + 1]
            #expect(Watchdog.allTicking(now: now, cores: 4, current: { threads[$0] }, sliceEnd: { ends[$0] }))
        }

        /// A core running a thread `lockupGrace` past its slice's end stops the refresh.
        @Test func aStoppedCoreStopsTheRefresh() {
            let now = 100 * Self.second
            let threads: [UInt64] = [7, 8, 9], ends: [UInt64] = [now, now, now - Watchdog.lockupGrace]
            #expect(!Watchdog.allTicking(now: now, cores: 3, current: { threads[$0] }, sliceEnd: { ends[$0] }))
        }

        /// Core 0 is not judged: a core that refreshes is running. With one core the refresh always goes on.
        @Test func coreZeroIsNotJudged() {
            let now = 100 * Self.second
            let threads: [UInt64] = [7, 8], ends: [UInt64] = [1, now]
            #expect(Watchdog.allTicking(now: now, cores: 2, current: { threads[$0] }, sliceEnd: { ends[$0] }))
            #expect(Watchdog.allTicking(now: now, cores: 1, current: { threads[$0] }, sliceEnd: { ends[$0] }))
        }
    }
}
