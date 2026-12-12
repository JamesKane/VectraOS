// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// The review of the per-arch entry code and the decoders it serves
/// (kernel/arch, Exceptions.swift; wave 4, docs/review.md): one check per
/// finding, on frames built as the entry code builds them, so nothing is
/// taken. Each says its result; the test panics once at the end if any
/// failed, so the first finding doesn't hide the rest.
///
/// - breakpoints: a kernel breakpoint resumes only at `arch_breakpoint`'s
///   instruction, on every arch (amd64 resumed every kernel int3, and lld
///   fills the gaps in text with them; rv64 every ebreak; arm64 any brk #0).
/// - overflow frames: the entry switched to the emergency stack (or took
///   #DF) and kept no record of the stack it left, so such a frame is
///   never resumed. arm64 took a slot-20 data abort at a user-access
///   instruction for a page fault, and a slot-23 SError for a corrected
///   one; rv64 handled an interrupt taken there as any other.
/// - asynchronous from user mode: amd64's NMI and #MC are the system's,
///   never the process's exception (arm64's SError and FIQ were fixed
///   before).
/// - accessor faults: a permission fault at a user-access instruction is
///   the page's, for the fault path; only the unprotected probe's is the
///   protection's refusal (arm64 took every one for PAN's, so a write to
///   a page mapped read only under a writable mapping failed).
/// - amd64's IST: NMI, #DF, #MC and #DB each on a stack of its own. A #DB
///   pending from MOV SS or POP SS is delivered at syscall_entry's first
///   instruction, in ring 0 on the user's rsp (CVE-2018-8897).
/// - a refused warm boot gives back every page it took.
enum ArchReviewSelfTest {
    nonisolated(unsafe) private static var failures = 0

    static func run(_ console: Uart) {
        failures = 0
        breakpoints(console)
        overflowFrames(console)
        asynchronous(console)
        accessorFaults(console)
        istStacks(console)
        warmBootRefusal(console)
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

    // MARK: Breakpoints

    /// A kernel breakpoint frame at `pc` (the instruction's address).
    private static func breakpoint(at pc: UInt64, immediate: UInt64 = 0) -> arch_exception_frame_t {
        var f = arch_exception_frame_t()
        #if arch(x86_64)
        f.vector = 3; f.cs = 0x08; f.rip = pc + 1  // int3 is a trap: rip past it
        #elseif arch(arm64)
        f.slot = 4; f.esr = (0x3C << 26) | immediate; f.elr = pc
        #elseif arch(riscv64)
        f.scause = 3; f.sstatus = 1 << 8; f.sepc = pc  // from S-mode
        #endif
        return f
    }

    private static func breakpoints(_ console: Uart) {
        let mine = ExceptionFrame.breakpointInstruction
        let elsewhere = mine + 0x40
        result(console, ExceptionFrame.isBreakpoint(breakpoint(at: mine)), "arch_breakpoint's breakpoint is resumed")
        result(console, !ExceptionFrame.isBreakpoint(breakpoint(at: elsewhere)) && !ExceptionFrame.isBreakpoint(breakpoint(at: elsewhere, immediate: 1)),
               "a kernel breakpoint instruction that isn't arch_breakpoint's isn't resumed")
    }

    // MARK: Overflow frames

    private static func overflowFrames(_ console: Uart) {
        // A data abort (translation fault) at a user-access instruction,
        // an interrupt, and a corrected SError, each taken where the
        // frame didn't fit.
        var fault = arch_exception_frame_t()
        var interrupt = arch_exception_frame_t()
        var serror = arch_exception_frame_t()
        #if arch(x86_64)
        fault.vector = 8; fault.cs = 0x08          // amd64 sees an overflow only as #DF
        interrupt = fault
        serror = fault
        #elseif arch(arm64)
        fault.slot = 16 + 4; fault.esr = (0x25 << 26) | 0x07
        interrupt.slot = 16 + 5
        serror.slot = 16 + 7; serror.esr = (0x2F << 26) | (0b110 << 10) | 0x11  // corrected
        #elseif arch(riscv64)
        fault.overflow = 1; fault.sstatus = 1 << 8; fault.scause = 13
        interrupt.overflow = 1; interrupt.sstatus = 1 << 8; interrupt.scause = (1 << 63) | 5
        serror = interrupt
        #endif
        ExceptionFrame.setProgramCounter(&fault, firstFixup)
        result(console, ExceptionFrame.entry(fault) == .overflow, "a fault on the emergency stack isn't paged in and resumed")
        result(console, ExceptionFrame.entry(interrupt) == .overflow,
               "an interrupt on the emergency stack isn't handled and resumed")
        result(console, ExceptionFrame.entry(serror) == .overflow,
               "an SError on the emergency stack isn't counted and resumed")
    }

    // MARK: Asynchronous exceptions from user mode

    private static func asynchronous(_ console: Uart) {
        #if arch(x86_64)
        var nmi = arch_exception_frame_t()
        nmi.vector = 2; nmi.cs = 0x2B
        var machineCheck = nmi
        machineCheck.vector = 18
        result(console, ExceptionFrame.entry(nmi) == .kernel && ExceptionFrame.entry(machineCheck) == .kernel,
               "an NMI or #MC in user mode is the system's, not the process's exception")
        #elseif arch(arm64)
        var serror = arch_exception_frame_t()
        serror.slot = 11
        result(console, ExceptionFrame.entry(serror) == .kernel, "an SError from EL0 is the system's first")
        #else
        result(console, true, "asynchronous exceptions from user mode: amd64 and arm64")
        #endif
    }

    // MARK: Accessor faults

    /// A kernel permission fault on a present user page at `pc`, with the
    /// state the accessor ran in.
    private static func permissionFault(at pc: UInt64) -> arch_exception_frame_t {
        var f = arch_exception_frame_t()
        #if arch(x86_64)
        f.vector = 14; f.cs = 0x08; f.error_code = 1 | 2  // present, write, supervisor
        f.rflags = pc == ExceptionFrame.unprotectedProbe ? 0 : 1 << 18  // AC: the accessors stac
        #elseif arch(arm64)
        f.slot = 4; f.esr = (0x25 << 26) | (1 << 6) | 0x0F  // write, permission, level 3
        f.spsr = 1 << 22  // PAN: set on every entry, ldtr/sttr run under it
        #elseif arch(riscv64)
        f.scause = 15; f.sstatus = 1 << 8
        if pc != ExceptionFrame.unprotectedProbe { f.sstatus |= 1 << 18 }  // SUM: the accessors set it
        #endif
        ExceptionFrame.setProgramCounter(&f, pc)
        return f
    }

    private static func accessorFaults(_ console: Uart) {
        result(console, !ExceptionFrame.userAccessBlocked(permissionFault(at: firstFixup)),
               "a permission fault in a user copy is the page's (copy on write, a clean pager page)")
        result(console, ExceptionFrame.userAccessBlocked(permissionFault(at: ExceptionFrame.unprotectedProbe)),
               "the unprotected probe's fault is the protection's")
    }

    // MARK: amd64's IST stacks

    private static func istStacks(_ console: Uart) {
        #if arch(x86_64)
        let base = withUnsafeBytes(of: idt_pointer) { unsafe $0.loadUnaligned(fromByteOffset: 2, as: UInt64.self) }
        func ist(_ vector: UInt64) -> UInt8 {
            unsafe UnsafePointer<UInt8>(bitPattern: UInt(base + 16 * vector + 4))!.pointee & 7
        }
        result(console, ist(1) != 0, "#DB runs on a stack of its own (IST), not on the rsp it interrupted")
        let four = (ist(2), ist(8), ist(18), ist(1))
        result(console, four.0 != 0 && four.1 != 0 && four.2 != 0 && four.0 != four.1 && four.0 != four.2
                   && four.1 != four.2 && four.3 != four.0 && four.3 != four.1 && four.3 != four.2,
               "NMI, #DF, #MC and #DB each on an IST of its own (a nested one doesn't overwrite another's frame)")
        #else
        result(console, true, "IST stacks: amd64 only")
        #endif
    }

    // MARK: Warm boot refusal

    private static func warmBootRefusal(_ console: Uart) {
        guard WarmBoot.saved != 0 else { return result(console, true, "a refused warm boot: no saved map") }
        let page = KernelLayout.pageSize
        let vmo: VmoPointer
        do throws(VmError) {
            let made = try Vmo(anonymous: 64 * page)
            made.writeWord(at: 0, 0x5A5A_5A5A)  // no ELF header: prepare refuses it after its file run is taken
            vmo = made.keep()
        } catch {
            panic("arch review: no memory for a VMO")
        }
        let before = pmm.freePages
        var refused = false
        do throws(Status) {
            try WarmBoot.boot(kernel: vmo, bootfs: vmo, cmdline: nil, started: 0)
        } catch {
            refused = error == .invalidArgs
        }
        let after = pmm.freePages
        vmo.release()
        result(console, refused && after == before, "a refused warm boot gives back every page it took")
    }

    /// The first user-access instruction in .croi_fixups that isn't the
    /// unprotected probe's (a PC a user copy faults at).
    private static var firstFixup: UInt64 {
        var here = croi_fixups_begin()
        while here < croi_fixups_end() {
            let entry = unsafe UnsafeRawPointer(bitPattern: UInt(here))!
            let pc = here &+ UInt64(bitPattern: Int64(unsafe entry.load(as: Int32.self)))
            if pc != ExceptionFrame.unprotectedProbe { return pc }
            here += 8
        }
        panic("arch review: no user-access instruction")
    }
}
