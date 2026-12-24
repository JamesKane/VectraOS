// [BM] Every trap into the amd64 kernel: arch/amd64/trap.S builds a frame (the Crucible's 22 words) and calls here. `abiMode` says which
// harness test is running, as on arm64 (kernel/src/User.swift): 1 the ABI test, 2 the address-space test, 3 the thread test.
import KernelC

func unexpectedTrap(_ frame: UInt64) -> Never {
    arch_set_cr3(arch_boot_pml4())                                                    // the report does not depend on the address space that may be what broke
    // The console without its lock, which another core may hold for good.
    putsRaw("\nathanor: PANIC: unexpected trap, vector "); putDecRaw(Crucible.readWord(frame + 15 * 8)); putsRaw(", error "); putHexRaw(Crucible.readWord(frame + 16 * 8))
    putsRaw(", rip "); putHexRaw(Crucible.readWord(frame + 17 * 8)); putsRaw(", cs "); putHexRaw(Crucible.readWord(frame + 18 * 8))
    putsRaw(", rsp "); putHexRaw(Crucible.readWord(frame + 20 * 8)); putsRaw(", r14 "); putHexRaw(Crucible.readWord(frame + 13 * 8))
    putsRaw(", cr2 "); putHexRaw(arch_cr2()); putKernelPlace(); putsRaw("\n")
    PanicRecord.end()
    arch_halt()
}

@_cdecl("kernel_trap")
public func kernelTrap(_ frame: UInt64) {
    let vector = Crucible.readWord(frame + 15 * 8)
    warmCheck()                                                                       // a warm boot asked for: this core halts, or (core 0) becomes the new kernel
    if vector == Crucible.shootdownVector { Crucible.serviceFlush(); Crucible.endOfInterrupt(); return }
    if vector == Crucible.kickVector {                                               // in the kernel it woke the core, and what it was for is in memory;
        if lapicHold == 1 { lapicHold = 2; return }                                   // lapicSelfTest's: left in service, with no end of interrupt
        Crucible.endOfInterrupt()                                                    // in a thread the kernel looks again at what runs here
        if abiMode == 3, Crucible.readWord(frame + 18 * 8) & 3 != 0 { threadTrap(frame, vector: vector) }
        return
    }
    if vector >= Crucible.lineVectorBase, vector < Crucible.lineVectorEnd {          // a Line's interrupt, on the core it was steered to (a wired one masked there first), then the end of the interrupt
        Lines.fire(key: UInt64(Crucible.currentCore) * 256 + vector); Crucible.endOfInterrupt()
        if abiMode == 3, Crucible.readWord(frame + 18 * 8) & 3 != 0 {                 // in a thread: a waiter it woke here may outrank it, as a kick
            threadTrap(frame, vector: Crucible.kickVector)
        }
        return
    }
    if vector == 255 { return }                                                      // spurious: no end of interrupt
    if vector == Crucible.timerVector, Crucible.readWord(frame + 18 * 8) & 3 == 0 {   // the timer, in an idle core's `hlt`
        Crucible.stopTimer(); Crucible.endOfInterrupt(); return
    }
    if vector == Crucible.timerVector, abiMode != 3 { Crucible.stopTimer(); Crucible.endOfInterrupt(); return }       // a tick nobody asked for: one a warm boot left pending
    if abiMode == 3 { threadTrap(frame, vector: vector); return }
    if vector == 0x100 {                                  // `syscall`
        if abiMode != 0 { abiSyscall(frame); return }
    } else if vector == 14 {                              // page fault: error bit 0 = protection (else not present), bit 1 = write
        let error = Crucible.readWord(frame + 16 * 8)
        if abiMode == 2 { vmFault(frame, address: arch_cr2(), write: error & 2 != 0, translation: error & 1 == 0); return }
    }
    unexpectedTrap(frame)
}
