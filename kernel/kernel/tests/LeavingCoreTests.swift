// [BM] What a core still uses when a thread leaves it, while another core ends that thread and its domain at once. A thread is anyone's from
// the moment its state or a queue shows it: it can be killed, discarded elsewhere and be its domain's last, so the domain is reaped before the
// core it left has taken its next step. Once that core was still on the domain's address space then, whose root the reap frees; the kernel is
// mapped through it, so the core lost its own code and stack when the frame was handed out again (arm64: a silent loop at kernel_exception).
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct LeavingCoreTests {
        /// A child of a maker whose one thread runs on core 0, on the child's address space.
        static func running() throws -> (maker: LastReferenceTests.Dom, child: ReapTests.Child, frame: UInt64) {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain()
            let c = try ReapTests.child(of: maker), f = FrameTable.alloc()!
            #expect(Kernel.begin(core: 0, frame: f) == .resume)
            #expect(Scheduler.current(0) == c.thread && Crucible.activeRoot == Domain.root(c.rec))
            return (maker, c, f)
        }

        /// The thread blocks (its fault went to a server, say) or its slice ends; before core 0 does anything else, core 1 kills the domain
        /// and discards the thread, the last: the reap frees the root.
        @Test(arguments: [false, true]) func aThreadThatLeavesACoreTakesItsAddressSpaceWithIt(requeue: Bool) throws {
            let (maker, c, _) = try Self.running()
            let root = Domain.root(c.rec)
            if requeue {                                                                    // one more waits there: a thief leaves a core its only thread
                Scheduler.enqueue(SchedulerTests.thread(maker.rec), on: 0)
                Scheduler.leave(0, requeue: true, ticks: 0)
            }
            else {                                                                          // asleep on a signal: a kill takes it out and wakes it
                let sig = try #require(Signals.create()), at = try #require(Arena.allocate(Kernel.arena(.signal), data: sig))
                if case .blocked = Signals.wait(sig, index: at.index, generation: at.generation, mask: 1, deadline: 0, me: c.thread, core: 0) {} else { Issue.record("not asleep") }
            }
            Crucible.hostCore = 1
            Domain.kill(c.rec, code: 5)
            #expect(Scheduler.pickNext(1) == nil)
            #expect(Domain.state(c.rec) == 3 && FrameTable.state(of: root) == .free)         // reaped on core 1
            #expect(Crucible.rootsFreedInUse == 0)
        }
    }
}
