// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// The review of the per-arch entry code and the decoders it serves
/// (kernel/arch, Exceptions.swift; wave 4, docs/review.md): one check per
/// finding, each on a frame built as the entry code builds it, so nothing
/// is taken. Each says its result; the test panics once at the end if any
/// failed, so the first finding doesn't hide the rest.
///
/// - a stray breakpoint: only `arch_breakpoint`'s instruction resumes in
///   the kernel. arm64 tells it by its immediate (87eb07a7); amd64 resumed
///   every kernel int3 (lld fills the gaps in text with them) and rv64
///   every kernel ebreak.
/// - an overflow frame: the entry switched to the emergency stack and
///   kept no record of the stack it left, so such a frame can't be
///   resumed. arm64 took a slot-20 data abort at a user-access
///   instruction for a page fault (paged in, interrupts on, on this CPU's
///   emergency stack); rv64 handled an interrupt taken there (and
///   preempted) as any other, returning onto the emergency stack's top.
/// - amd64's #DB on a stack of its own: a #DB pending from MOV SS or POP SS
///   is delivered after the SYSCALL that follows, at syscall_entry's first
///   instruction, in ring 0 on the user's rsp and GS (CVE-2018-8897). A
///   user watchpoint (THREAD_STATE_DEBUG_REGS) arms one. Without an IST,
///   the CPU pushes the frame where user space pointed rsp.
enum ArchReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        strayBreakpoint(console)
        overflowFrames(console)
        debugStack(console)
        guard failures == 0 else { panic("arch review: checks failed") }
        console.write("  review: the arch findings all fixed\n")
    }

    /// This test's checks alone, with `croi.test=arch-review`.
    static func runAlone(_ console: Uart) {
        if !SelfTests.kernel, named("arch-review") { run(console) }
    }

    private static func named(_ name: StaticString) -> Bool {
        let wanted = unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount)
        return BootOptions.listed(in: "croi.test=") { item in
            guard item.count == wanted.count else { return false }
            for i in 0..<item.count where item[i] != wanted[i] { return false }
            return true
        }
    }

    private static func result(_ console: Uart, _ ok: Bool, _ name: StaticString) {
        console.write(ok ? "  review: pass " : "  review: FAIL ")
        console.write(name)
        console.write("\n")
        if !ok { failures += 1 }
    }

    /// Somewhere in the kernel's text that isn't `arch_breakpoint`.
    private static var elsewhere: UInt64 {
        let here: @convention(c) () -> Void = arch_breakpoint
        return UInt64(UInt(bitPattern: unsafe unsafeBitCast(here, to: UnsafeRawPointer.self))) + 0x40
    }

    // MARK: A stray breakpoint

    private static func strayBreakpoint(_ console: Uart) {
        var f = arch_exception_frame_t()
        #if arch(x86_64)
        f.vector = 3; f.cs = 0x08; f.rip = elsewhere + 1  // int3 is a trap: rip past it
        #elseif arch(arm64)
        f.slot = 4; f.esr = (0x3C << 26) | 1; f.elr = elsewhere  // brk #1, a Swift trap
        #elseif arch(riscv64)
        f.scause = 3; f.sstatus = 1 << 8; f.sepc = elsewhere  // from S-mode
        #endif
        let fromKernel = !ExceptionFrame.fromUser(f)
        result(console, fromKernel && !ExceptionFrame.isBreakpoint(f),
               "a kernel breakpoint instruction that isn't arch_breakpoint's isn't resumed")
    }

    // MARK: Overflow frames

    private static func overflowFrames(_ console: Uart) {
        // A data abort (translation fault) at a user-access instruction,
        // and an interrupt, each taken where the frame didn't fit.
        var fault = arch_exception_frame_t()
        var interrupt = arch_exception_frame_t()
        #if arch(x86_64)
        fault.vector = 8; fault.cs = 0x08          // amd64 sees an overflow only as #DF
        interrupt.vector = 8; interrupt.cs = 0x08
        #elseif arch(arm64)
        fault.slot = 16 + 4; fault.esr = (0x25 << 26) | 0x07
        interrupt.slot = 16 + 5
        #elseif arch(riscv64)
        fault.overflow = 1; fault.sstatus = 1 << 8; fault.scause = 13
        interrupt.overflow = 1; interrupt.sstatus = 1 << 8; interrupt.scause = (1 << 63) | 5
        #endif
        fault.x_pc = croi_review_fixup_pc()
        result(console, ExceptionFrame.isStackOverflow(fault) && ExceptionFrame.pageFault(fault) == nil
                   && !ExceptionFrame.isInterrupt(fault) && !ExceptionFrame.isBreakpoint(fault),
               "a fault on the emergency stack isn't paged in and resumed")
        result(console, ExceptionFrame.isStackOverflow(interrupt) && !ExceptionFrame.isInterrupt(interrupt),
               "an interrupt on the emergency stack isn't handled and resumed")
    }

    // MARK: amd64's #DB

    private static func debugStack(_ console: Uart) {
        #if arch(x86_64)
        let base = withUnsafeBytes(of: idt_pointer) { unsafe $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self) }
        let ist = unsafe UnsafePointer<UInt8>(bitPattern: UInt(base + 16 * 1 + 4))!.pointee & 7
        result(console, ist != 0, "#DB runs on a stack of its own (IST), not on the rsp it interrupted")
        #else
        result(console, true, "#DB on its own stack: amd64 only")
        #endif
    }
}

/// The first user-access instruction in .croi_fixups (a PC a user copy
/// faults at).
private func croi_review_fixup_pc() -> UInt64 {
    let here = croi_fixups_begin()
    let entry = unsafe UnsafeRawPointer(bitPattern: UInt(here))!
    return here &+ UInt64(bitPattern: Int64(unsafe entry.load(as: Int32.self)))
}

extension arch_exception_frame_t {
    /// The PC, whatever the arch calls it.
    fileprivate var x_pc: UInt64 {
        get { ExceptionFrame.programCounter(self) }
        set { ExceptionFrame.setProgramCounter(&self, newValue) }
    }
}
