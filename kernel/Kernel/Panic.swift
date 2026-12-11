import CKernel
import Fmt
import Synchronization

/// The console that panics and exception reports go to. Set as soon as
/// kernel_main has a UART, and moved when the UART mapping moves.
nonisolated(unsafe) var panicConsole: Uart?

/// Breakpoints taken and resumed (see the boot self-test in kernel_main).
nonisolated(unsafe) var breakpointsHandled = 0

/// The panicking CPU's number + 1, once one has claimed the panic; a
/// claim is an exchange of `claimed` (one AMO), then this.
private let claimed = Atomic<UInt32>(0)
private let panickingCpu = Atomic<UInt32>(0)
/// Panics inside the panic, on the panicking CPU.
private let nested = Atomic<UInt32>(0)

/// How long a panic waits for the other CPUs to stop: a CPU spinning with
/// interrupts masked (on a lock the panicking CPU holds) never will.
private var stopPatience: UInt64 { 100_000_000 }

/// Reports a fatal kernel error and resets the machine (Zircon's default),
/// or with `croi.halt_on_panic=true` stops it there, its watchdog off so the
/// halt lasts; `croi.panic=warmboot` goes into a new kernel instead.
///
/// In order: interrupts masked for good; the panic claimed (a CPU that
/// panics while another does stops itself, so one report and one record
/// are made); the other CPUs stopped, so nothing runs on through a broken
/// kernel and the boot CPU's watchdog refresh ends with them; the console
/// report; the record (D191); then the way out. A panic inside the panic
/// (a fault while reporting) skips to the way out.
func panic(_ message: StaticString) -> Never {
    _ = arch_interrupts_save()  // masked from here on
    let me = Cpu.current + 1
    if claimed.exchange(1, ordering: .acquiringAndReleasing) != 0 {
        // Claimed already: by this CPU, a panic inside the panic; else by
        // another, which is stopping the rest.
        guard panickingCpu.load(ordering: .acquiring) == me else { Ipi.stopThisCpu() }
        // A third time (the way out faulted too): no more reporting.
        guard nested.wrappingAdd(1, ordering: .relaxed).oldValue == 0 else { arch_halt() }
        panicConsole?.write("\ncroi kernel: PANIC inside the panic: ")
        panicConsole?.write(message)
        panicConsole?.write("\n")
        leaveAfterPanic()
    }
    panickingCpu.store(me, ordering: .releasing)
    let warm = WarmBoot.wanted
    Ipi.prepareStop(offline: warm)
    let targets = Ipi.otherReadyCpus
    let stopped = Ipi.stopOthers(patience: stopPatience, offline: warm)
    Ipi.forgetUnstopped()
    if let console = panicConsole {
        console.goDirect()
        console.write("\ncroi kernel: PANIC: ")
        console.write(message)
        console.write("\n")
        KernelLayout.describeImage(to: console)  // to symbolize what came before
        console.write("\n")
    }
    PanicRecord.write(message)  // D191: the next boot finds it, after a reset too
    // croi.panic=warmboot (D191): into the next kernel, which keeps RAM; it returns only
    // when that can't be done, and the reset is the way out.
    WarmBoot.enterAfterPanic(stopped: stopped, targets: targets)
    leaveAfterPanic()
}

/// A panic's end: a reset, or with `croi.halt_on_panic=true` (and no warm
/// boot asked for, which a reset is the fallback of) a halt.
private func leaveAfterPanic() -> Never {
    if !WarmBoot.wanted, BootOptions.has("croi.halt_on_panic=true") {
        Watchdog.stop()  // a halt stays a halt
        panicConsole?.write("croi kernel: halted (croi.halt_on_panic=true)\n")
        arch_halt()
    }
    panicConsole?.write("croi kernel: resetting\n")
    Power.resetAfterPanic()
    panicConsole?.write("croi kernel: the reset didn't happen; halted\n")
    arch_halt()
}

extension TextOutput {
    /// Writes `name=0x…` padded into a column, for register dumps.
    func write(register name: StaticString, _ value: UInt64) {
        write(" ")
        write(name)
        write("=")
        var digits = InlineArray<16, UInt8>(repeating: UInt8(ascii: "0"))
        var v = value
        for i in (0..<16).reversed() {
            let d = UInt8(truncatingIfNeeded: v & 0xF)
            digits[i] = d < 10 ? UInt8(ascii: "0") + d : UInt8(ascii: "a") + d - 10
            v >>= 4
        }
        write(utf8: digits.span)
    }
}
