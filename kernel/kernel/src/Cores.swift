// [BM] What the cores tell each other outside a thread: the words they share, how a core is woken, and what a core does while it runs no thread.
import KernelC

/// The words the cores share, each on a line of its own, in the image's .bss (arch.S), which the loader and a warm boot zero.
@inline(__always) func coreWord(_ line: UInt64) -> UInt64 { arch_core_words() + line * 128 }
nonisolated(unsafe) var coresOnline: UInt64 = 1

func ptr(_ address: UInt64) -> UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))! }
@inline(__always) func rd(_ a: UInt64) -> UInt64 { Crucible.readWord(a) }
@inline(__always) func wr(_ a: UInt64, _ v: UInt64) { Crucible.writeWord(a, v) }

func fatal(_ why: StaticString) -> Never {
    putsRaw("athanor: PANIC: "); putsRaw(why); putsRaw("\n"); PanicRecord.end(); arch_psci_system_off()
}

/// Every core but the boot core, from its start: it runs threads while there are any for it (`mcGo`), takes interrupts while the system runs, and
/// sleeps otherwise.
func secondaryLoop(_ core: UInt64) -> Never {
    while true {
        warmCheck()
#if !ATHANOR_RELEASE
        holdLockIfAsked()
#endif
        if unsafe NativeWorld.load(ptr(mcGoAddress), .acquire) == 1, unsafe core < NativeWorld.load(ptr(mcCoresAddress), .acquire) {    // a core past the count goes on taking interrupts below
            athanorCoreLoop(core)
            while unsafe NativeWorld.load(ptr(mcGoAddress), .acquire) == 1, unsafe NativeWorld.load(ptr(mcDoneAddress), .acquire) == 1 { arch_wfe(); warmCheck() }   // until the run ends, or the next begins (it clears mcDone first)
        }
        if unsafe NativeWorld.load(interruptsEverywhere(), .acquire) == 1 { arch_wfi(); warmCheck(); drainInterrupts(); continue }
        arch_wfe()
    }
}
