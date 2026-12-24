// [BM] debug(op, ...) on the host (design 10): list and open a domain's threads, stop and resume one, read and write its memory and registers.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct DebugTests {
        typealias W = IpcTests.World

        /// Words into the server's user memory at `base + offset`, and back.
        static func put(_ w: W, _ offset: UInt64, _ values: UInt64...) {
            for (i, v) in values.enumerated() { Crucible.writeWord(Thread.messageAddress(w.server) + UInt64(i) * 8, v) }
            #expect(UserMemory.write(w.dom, w.base + offset, words: UInt64(values.count), from: Thread.messageAddress(w.server)))
        }
        static func get(_ w: W, _ offset: UInt64, _ index: UInt64 = 0) -> UInt64 {
            #expect(UserMemory.read(w.dom, w.base + offset, words: index + 1, to: Thread.messageAddress(w.server)))
            return Crucible.readWord(Thread.messageAddress(w.server) + index * 8)
        }

        @Test func aDebuggerListsOpensStopsAndResumesAThread() {
            let w = IpcTests.world()
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .debug, 0, k.handle, 0, w.base + 0x400, 8) == 0 && KillTests.r1(w) == 1)
            let id = Self.get(w, 0x400)
            #expect(id == Thread.selfIndex(k.thread) | Thread.selfGeneration(k.thread) << 24)
            #expect(KillTests.s(w, .debug, 1, k.handle, id) == 0)
            let th = KillTests.r1(w)
            #expect(KillTests.s(w, .debug, 4, th, w.base + 0x500, 4) == Status.busy.rawValue)             // it runs: its registers are not saved
            #expect(KillTests.s(w, .debug, 2, th) == 0 && KillTests.r1(w) == 1)
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .tick, frame: k.frame) == .idle)                  // its next tick parks it
            #expect(Thread.state(k.thread) == .blocked && Thread.blockedOn(k.thread) == Scheduler.parked)
            #expect(KillTests.s(w, .debug, 4, th, w.base + 0x500, 4) == 0 && KillTests.r1(w) == 4)
            Self.put(w, 0x600, 11, 22, 33, 44)
            #expect(KillTests.s(w, .debug, 5, th, w.base + 0x600, 4) == 0)
            #expect(KillTests.s(w, .debug, 4, th, w.base + 0x700, 4) == 0)
            #expect(Self.get(w, 0x700, 0) == 11 && Self.get(w, 0x700, 3) == 44)
            #expect(KillTests.s(w, .debug, 3, th) == 0 && KillTests.r1(w) == 0)
            #expect(Thread.state(k.thread) == .ready)
            #expect(KillTests.s(w, .debug, 5, th, w.base + 0x600, 4) == Status.busy.rawValue)            // only a parked thread takes registers
        }

        @Test func memoryIsReadAndWrittenThroughTheTargetsMappings() {
            let w = IpcTests.world()
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .memCreate, 1, 1) == 0); let mem = KillTests.r1(w)
            #expect(KillTests.s(w, .vmMap, k.handle, mem, 0, 4096, 0, 3) == 0); let va = KillTests.r1(w)
            Self.put(w, 0x400, 0xabcd, 0x1234)
            #expect(KillTests.s(w, .debug, 7, k.handle, va + 8, w.base + 0x400, 2) == 0 && KillTests.r1(w) == 2)
            #expect(KillTests.s(w, .debug, 6, k.handle, va + 8, w.base + 0x500, 2) == 0)
            #expect(Self.get(w, 0x500, 0) == 0xabcd && Self.get(w, 0x500, 1) == 0x1234)
            #expect(KillTests.s(w, .debug, 6, k.handle, va + 4096, w.base + 0x500, 1) == Status.invalid.rawValue)   // not mapped
            #expect(KillTests.s(w, .debug, 6, k.handle, va + 4, w.base + 0x500, 1) == Status.invalid.rawValue)        // not word aligned
            #expect(KillTests.s(w, .debug, 9) == Status.invalid.rawValue)
        }
    }
}
