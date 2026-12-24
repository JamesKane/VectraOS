// [BM] The way in for every synchronous exception from EL0: `abiMode` (AbiTest.swift) says who takes it.
import KernelC

@_cdecl("kernel_sync_lower")
public func kernelSyncLower(_ frame: UnsafeMutablePointer<UInt64>, _ esr: UInt64, _ disr: UInt64) {
    if abiMode == 3, disr >> 31 & 1 != 0 {                                                     // an SError deferred at entry: the thread's fault, before what it asked
        if esr >> 26 == 0x15 { unsafe frame[32] &-= 4 }                                         // a call is made again if the thread is resumed
        unsafe serrorTrap(frame, syndrome: deferredSError(disr)); return
    }
    if abiMode == 3 { unsafe threadTrap(frame, esr); return }                                  // the thread test (ThreadTest.swift)
    if abiMode == 2, esr >> 26 == 0x24 {
        let dfsc = esr & 0x3f
        vmFault(UInt64(UInt(bitPattern: frame)), address: arch_far(), write: esr & (1 << 6) != 0, translation: dfsc >= 4 && dfsc <= 7); return
    }          // the address-space test (VmTest.swift)
    if abiMode != 0, esr >> 26 == 0x15 { abiSyscall(UInt64(UInt(bitPattern: frame))); return }          // the ABI test (AbiTest.swift)
    let elr = unsafe frame[32]                // nobody asked for it: said, and the machine stops
    putsRaw("athanor: PANIC: EL0 exception with no taker: esr "); putHexRaw(esr); putsRaw(" elr "); putHexRaw(elr)
    putsRaw(" core "); putDecRaw(arch_core_index()); putsRaw(" x8 "); putDecRaw(unsafe frame[8]); putsRaw("\n")
    PanicRecord.end()
    arch_psci_system_off()
}
