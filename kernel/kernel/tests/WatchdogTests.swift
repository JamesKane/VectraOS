// [BM] The SBSA watchdog's refresh and lockup detection (core/Watchdog.swift): core 0 refreshes the watchdog only while every other core goes on, so
// a core that stopped (a device read that never completes, a domain's end that waits for ever) is reported and then the machine resets. The reaps
// here are real ones (`Domain.kill`), on core 2; what the looking core does meanwhile runs inside the unmap of a page.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct WatchdogTests {
        static let second: UInt64 = 1_000_000_000

        /// Cores that run threads inside their slices, or run none, keep the refresh going.
        @Test func coresTakingTheirTicksKeepTheRefresh() {
            let now = 100 * Self.second
            let from: [UInt64] = [7, now + 1, now - 1, 0, now - Watchdog.lockupGrace + 1]
            #expect(Watchdog.allTicking(now: now, cores: 5, silentFrom: { from[$0] }))
        }

        /// A core silent for `lockupGrace` stops the refresh.
        @Test func aStoppedCoreStopsTheRefresh() {
            let now = 100 * Self.second
            let from: [UInt64] = [now, now, now - Watchdog.lockupGrace]
            #expect(!Watchdog.allTicking(now: now, cores: 3, silentFrom: { from[$0] }))
        }

        /// Core 0 is not judged: a core that refreshes is running. With one core the refresh always goes on.
        @Test func coreZeroIsNotJudged() {
            let now = 100 * Self.second
            let from: [UInt64] = [1, now]
            #expect(Watchdog.allTicking(now: now, cores: 2, silentFrom: { from[$0] }))
            #expect(Watchdog.allTicking(now: now, cores: 1, silentFrom: { from[$0] }))
        }

        struct Report: Equatable { var core: Int, thread: UInt64, ending: UInt64, late: UInt64 }
        nonisolated(unsafe) static var reports: [Report] = []
        nonisolated(unsafe) static var refreshes = 0

        /// Lockup detection and the refresh on, four cores, and a domain with `pages` pages mapped and no thread. With `running`, core 2 runs a
        /// thread of another domain, as one that calls domain_kill; without, it runs none, as after a domain's last thread has ended there.
        static func world(pages: UInt64, running: Bool) throws -> (rec: UInt64, thread: UInt64) {
            _ = KernelTests.boot()
            Crucible.clock = 100 * second
            let maker = LastReferenceTests.domain()
            let hc = LastReferenceTests.call(maker, .domainCreate).r1, m = LastReferenceTests.call(maker, .memCreate, pages, 0).r1
            guard case .entry(let e) = CapTable.find(maker.table, Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { throw ReapTests.Missing() }
            let rec = Arena.data(Kernel.arena(.domain), e.index)
            let map = Syscall.dispatch(table: maker.table, arena: { Kernel.arena($0) }, number: UInt64(Call.vmMap.rawValue), hc, m, 0, pages * 4096, 0, 3, domain: maker.rec)
            #expect(map.status == .ok)
            var p: UInt64 = 0
            while p < pages { if !Domain.fault(rec, map.r1 + p * 4096, want: .write) { throw ReapTests.Missing() }; p += 1 }
            var t: UInt64 = 0
            if running {
                t = SchedulerTests.thread(maker.rec)
                Scheduler.enqueue(t, on: 2)
                Crucible.hostCore = 2
                #expect(Scheduler.pickNext(2) == t)
                Deadlines.beginSlice(2, now: Crucible.clock)
            }
            reports = []; refreshes = 0
            Watchdog.watchLockups { WatchdogTests.reports.append(WatchdogTests.Report(core: $0, thread: $1, ending: $2, late: $3)) }
            Watchdog.refreshing { WatchdogTests.refreshes += 1 }
            return (rec, t)
        }
        static func off() { Watchdog.watchLockups(nil); Watchdog.refreshing(nil); Crucible.duringUnmap = nil; Crucible.hostCore = 0 }
        /// A second passes, and core 0's timer fires, while core 2 is where it is.
        static func aSecondOnCore0() { Crucible.clock += second; Crucible.hostCore = 0; Watchdog.tick(0); Crucible.hostCore = 2 }

        /// A reap that never gets past one page: reported once, with the domain, though the core runs no thread; and nothing refreshes the watchdog
        /// from then on. When the reap goes on after all, so does the refresh.
        @Test(arguments: [false, true]) func aReapThatSticksIsReportedAndStopsTheRefresh(running: Bool) throws {
            let w = try Self.world(pages: 3, running: running)
            defer { Self.off() }
            var stuck: (reports: [Report], refreshes: Int) = ([], 0), before = 0
            Crucible.duringUnmap = {
                for _ in 0..<5 { Self.aSecondOnCore0() }                                    // its step is first seen after one: 4 s
                before = Self.reports.count
                for _ in 0..<20 { Self.aSecondOnCore0() }
                stuck = (Self.reports, Self.refreshes)
            }
            Crucible.hostCore = 2
            Domain.kill(w.rec, code: 5)
            #expect(before == 0 && stuck.refreshes == 5)
            #expect(stuck.reports == [Report(core: 2, thread: w.thread, ending: w.rec, late: Watchdog.lockupGrace)])
            #expect(Watchdog.ending(2) == 0)                                                  // the reap is done, and says so
            Self.aSecondOnCore0()
            #expect(Self.refreshes == 6 && Self.reports.count == 1)
        }

        /// A reap that takes far longer than `lockupGrace`, its core taking no tick all the while, but goes on: no report, and the refresh goes on.
        @Test(arguments: [false, true]) func aLongReapThatGoesOnIsNotReported(running: Bool) throws {
            let holds = 12
            let w = try Self.world(pages: UInt64(64 * holds), running: running)
            defer { Self.off() }
            var unmapped = 0, seconds = 0
            func page() {
                if unmapped % 64 == 0 { for _ in 0..<4 { Self.aSecondOnCore0(); seconds += 1 } }        // 4 s in each hold of the domain's lock
                unmapped += 1
                Crucible.duringUnmap = page
            }
            Crucible.duringUnmap = page
            Crucible.hostCore = 2
            Domain.kill(w.rec, code: 5)
            Self.aSecondOnCore0()                                                             // a thread's own late tick comes only when the kernel is left
            #expect(unmapped == 64 * holds && seconds == 4 * holds && UInt64(seconds) * Self.second > 5 * Watchdog.lockupGrace)
            #expect(Self.reports.isEmpty && Self.refreshes == seconds + 1)
        }

        /// The end of a big object is a reap's longest single thing: each frame it gives back is a step. Outside a reap a frame freed is none.
        @Test func aFrameFreedIsAStepOfTheReapAndOfNothingElse() {
            _ = KernelTests.boot()
            Crucible.clock = 100 * Self.second; Crucible.hostCore = 2
            defer { Self.off() }
            func silent(_ clock: UInt64) -> UInt64 { Crucible.clock = clock; return Watchdog.silentFrom(2, now: clock) }
            #expect(silent(100 * Self.second) == 0)
            #expect(Watchdog.reaping(FrameTable.alloc()!) == 0)
            #expect(silent(101 * Self.second) == 101 * Self.second && silent(103 * Self.second) == 101 * Self.second)
            CoreFrames.free(CoreFrames.alloc())
            #expect(silent(104 * Self.second) == 104 * Self.second)
            #expect(Watchdog.reaping(0) != 0)
            _ = silent(105 * Self.second)
            CoreFrames.free(CoreFrames.alloc())
            #expect(silent(106 * Self.second) == 0)
        }
    }
}
