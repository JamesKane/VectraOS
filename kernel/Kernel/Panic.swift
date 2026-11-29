import CKernel
import Fmt

/// The console that panics and exception reports go to. Set as soon as
/// kernel_main has a UART, and moved when the UART mapping moves.
nonisolated(unsafe) var panicConsole: Uart?

/// Breakpoints taken and resumed (see the boot self-test in kernel_main).
nonisolated(unsafe) var breakpointsHandled = 0

/// Reports a fatal kernel error and stops this CPU, or with
/// `croi.halt_on_panic=false` resets the machine (Zircon's
/// kernel.halt-on-panic, whose default is the reverse), so a board left
/// alone comes back to its default boot entry.
func panic(_ message: StaticString) -> Never {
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
    // when that can't be done, and the reset below is the way out.
    WarmBoot.enterAfterPanic()
    if WarmBoot.wanted {  // asked for, and it didn't go: a reset is the fallback, not a halt
        panicConsole?.write("croi kernel: resetting (the warm boot after the panic did not happen)\n")
        Power.resetAfterPanic()
    }
    if BootOptions.has("croi.halt_on_panic=false") {
        panicConsole?.write("croi kernel: resetting (croi.halt_on_panic=false)\n")
        Power.resetAfterPanic()
    }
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
