// [BM] addr_wait and addr_wake on the host: two threads on two virtual cores, a word in a mapped page.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct WaitTests {
        /// A domain with one zero-fill page at `Domain.firstMappable`, threads on cores 0 and 1, each with its own trap frame.
        static func world() -> (dom: UInt64, a: UInt64, b: UInt64, fa: UInt64, fb: UInt64, word: UInt64) {
            let (d, fa) = KernelTests.boot()
            let fb = FrameTable.alloc()!
            let m = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: false)!
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), m.index))
            let (st, va) = Domain.map(d, header: h, objectPages: 1, offset: 0, pages: 1, hint: 0, access: Access(bits: 3), ceiling: Access(bits: 3), eager: false)
            #expect(st == .ok)
            let a = KernelTests.makeOn0(d, arg: 1)
            let b = Thread.create(domain: d, sched: Thread.sched(a), entry: 0x10000, sp: 0, arg: 2, core: 1)!
            Scheduler.enqueue(b, on: 1)
            Crucible.hostCore = 0; #expect(Kernel.begin(core: 0, frame: fa) == .resume)
            Crucible.hostCore = 1; #expect(Kernel.begin(core: 1, frame: fb) == .resume)
            return (d, a, b, fa, fb, va)
        }
        static func store(_ d: UInt64, _ va: UInt64, _ v: UInt64) {
            _ = Domain.fault(d, va & ~4095, want: .write)
            Crucible.writeWord(Crucible.translate(Domain.root(d), va)!.pa, v)
        }

        @Test func aThreadSleepsWhileTheWordHoldsWhatItExpectedAndWakes() throws {
            let w = Self.world()
            Crucible.hostCore = 0
            KernelTests.call(w.fa, .addrWait, w.word, 0, 0, 0)
            #expect(Kernel.enter(core: 0, cause: .call, frame: w.fa) == .idle)                       // a sleeps; core 0 has nothing else
            #expect(Thread.state(w.a) == .blocked && Wait.waiting == 1)
            Crucible.hostCore = 1; Crucible.kicks = []
            Self.store(w.dom, w.word, 1)                                                            // b changes the word ...
            KernelTests.call(w.fb, .addrWake, w.word, 1)
            #expect(Kernel.enter(core: 1, cause: .call, frame: w.fb) == .resume)
            #expect(Crucible.readWord(w.fb + 8) == 1)                                               // ... and one thread was woken
            #expect(Thread.state(w.a) == .ready && Wait.waiting == 0 && Crucible.kicks == [0])
            Crucible.hostCore = 0
            #expect(Kernel.begin(core: 0, frame: w.fa) == .resume && Crucible.readWord(w.fa) == 0)  // a resumes with status ok
        }

        @Test func aWordThatChangedDoesNotSleep() throws {
            let w = Self.world()
            Self.store(w.dom, w.word, 5)
            Crucible.hostCore = 0
            KernelTests.call(w.fa, .addrWait, w.word, 0, 0, 0)                                      // expected 0, but it holds 5
            #expect(Kernel.enter(core: 0, cause: .call, frame: w.fa) == .resume)
            #expect(Crucible.readWord(w.fa) == UInt64(Status.wouldBlock.rawValue) && Wait.waiting == 0 && Thread.state(w.a) == .running)
        }

        @Test func aWakeWithNoWaiterWakesNobodyAndOnlyTheKeyIsWoken() throws {
            let w = Self.world()
            Crucible.hostCore = 1
            KernelTests.call(w.fb, .addrWake, w.word, 5)
            #expect(Kernel.enter(core: 1, cause: .call, frame: w.fb) == .resume && Crucible.readWord(w.fb + 8) == 0)
            Crucible.hostCore = 0
            KernelTests.call(w.fa, .addrWait, w.word, 0, 0, 0); _ = Kernel.enter(core: 0, cause: .call, frame: w.fa)
            Crucible.hostCore = 1
            KernelTests.call(w.fb, .addrWake, w.word + 8, 5)                                         // another word: not this one
            _ = Kernel.enter(core: 1, cause: .call, frame: w.fb)
            #expect(Crucible.readWord(w.fb + 8) == 0 && Thread.state(w.a) == .blocked)
        }

        /// More threads wait at once than one frame of records would hold, at four addresses: none is refused, a wake takes those of its address only, the
        /// oldest first, as many as it asks for; one whose wait is cancelled is not woken.
        @Test func anyNumberOfThreadsWaits() throws {
            let w = Self.world()
            var waiters: [UInt64] = []
            Crucible.hostCore = 0
            for k in 0..<300 as Range<UInt64> {
                let t = k == 0 ? w.a : KernelTests.makeOn0(w.dom, arg: 10 + k)
                if k != 0 { #expect(Kernel.begin(core: 0, frame: w.fa) == .resume && Scheduler.current(0) == t) }
                waiters.append(t)
                KernelTests.call(w.fa, .addrWait, w.word + k % 4 * 4, 0, 0, 0)
                #expect(Kernel.enter(core: 0, cause: .call, frame: w.fa) == .idle && Thread.state(t) == .blocked)
            }
            #expect(Wait.waiting == 300 && Wait.cancel(waiters[5]) && !Wait.cancel(waiters[5]) && Wait.waiting == 299)
            #expect(Wait.wake(domain: w.dom, address: w.word + 4, count: 2) == 2)
            #expect((0..<300).filter { Thread.state(waiters[$0]) == .ready } == [1, 9])
            #expect(Wait.wake(domain: w.dom, address: w.word + 4, count: ~0) == 72 && Wait.wake(domain: w.dom, address: w.word + 4, count: 1) == 0)
            #expect((0..<300).filter { Thread.state(waiters[$0]) == .ready } == (0..<300).filter { $0 % 4 == 1 && $0 != 5 } && Wait.waiting == 225)
        }

        /// Two cores wake one address as a third of its waiters is taken out: each waiter is taken once, by one of them.
        @Test func wakesAndTimeoutsMeetOnTwoCores() throws {
            let w = Self.world()
            var waiters: [UInt64] = []
            Crucible.hostCore = 0
            for k in 0..<300 as Range<UInt64> {
                let t = k == 0 ? w.a : KernelTests.makeOn0(w.dom, arg: 10 + k)
                if k != 0 { #expect(Kernel.begin(core: 0, frame: w.fa) == .resume) }
                waiters.append(t)
                KernelTests.call(w.fa, .addrWait, w.word, 0, 0, 0)
                #expect(Kernel.enter(core: 0, cause: .call, frame: w.fa) == .idle)
            }
            let word = Cores.meet + 128
            Crucible.writeWord(word, 0)
            Cores.two { k in
                if k == 0 { while true { let n = Wait.wake(domain: w.dom, address: w.word, count: 50); for _ in 0..<n { Cores.count(word) }; if n < 50 { break } } }
                else {
                    for i in stride(from: 0, to: 300, by: 3) where Wait.cancel(waiters[i]) { Cores.count(word); _ = Scheduler.wake(waiters[i]) }
                    for _ in 0..<Wait.wake(domain: w.dom, address: w.word, count: ~0) { Cores.count(word) }
                }
            }
            #expect(Cores.read(word) == 300 && Wait.waiting == 0 && waiters.allSatisfy { Thread.state($0) == .ready })
        }

        @Test func badArgumentsAreRefused() throws {
            let w = Self.world()
            Crucible.hostCore = 0
            for (args, want) in [([w.word, 0, 5, 0], Status.timedOut), ([w.word, 0, 0, 9], .unsupported), ([w.word + 1, 0, 0, 0], .invalid), ([0x10, 0, 0, 0], .invalid), ([0x7000_0000, 0, 0, 0], .invalid)] as [([UInt64], Status)] {
                KernelTests.call(w.fa, .addrWait, args[0], args[1], args[2], args[3])
                #expect(Kernel.enter(core: 0, cause: .call, frame: w.fa) == .resume)
                #expect(Crucible.readWord(w.fa) == UInt64(want.rawValue), "\(args)")
            }
        }
    }
}
