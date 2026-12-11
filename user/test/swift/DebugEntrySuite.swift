import CroiRuntime

#if arch(x86_64)
@_extern(c, "debug_entry_selector_address") func debugEntrySelectorAddress() -> UInt64
@_extern(c, "debug_entry_probe_moved_address") func debugEntryProbeMovedAddress() -> UInt64
@_extern(c, "debug_entry_probe_shadow_address") func debugEntryProbeShadowAddress() -> UInt64
@_extern(c, "debug_entry_probe") func debugEntryProbe(_ argument: UInt64)
@_extern(c, "debug_entry_syscall") func debugEntrySyscall(_ argument: UInt64)
@_extern(c, "debug_entry_breakpoint") func debugEntryBreakpoint(_ argument: UInt64)

/// amd64's #DB at a kernel entry (CVE-2018-8897; review, wave 4): a thread
/// whose debugger put a watchpoint on a selector loads SS from it, then
/// enters the kernel with SYSCALL or INT3. The #DB that MOV SS left
/// pending arrives at the entry's first instruction, in ring 0 on the
/// user's rsp and GS; the kernel takes it on its own stack and goes on.
/// Before, it pushed its frame where user space pointed rsp (with SMAP a
/// double fault, the kernel down). DebugEntrySuite.c has the instructions.
///
/// A probe first asks whether this CPU holds the #DB over the instruction
/// after MOV SS: QEMU's emulator doesn't, so there the #DB comes in user
/// mode, before the kernel is entered, and the entry checks are skipped
/// (the suite says so); KVM and hardware do.
enum DebugEntryChecks {
    static func run() {
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, UInt64(td_runtime_process_self), 0, Sys.address(&raw)) == 0,
              "this process's exception channel")
        let channel = Handle(adopting: raw)
        let probe: @convention(c) (UInt64) -> Void = { debugEntryProbe($0) }
        guard heldOver(channel, Thread(probe, 0)) else {
            print("swift: objects: this CPU doesn't hold a #DB over MOV SS (an emulator): the debug entry checks skipped")
            return
        }
        let syscall: @convention(c) (UInt64) -> Void = { debugEntrySyscall($0) }
        let breakpoint: @convention(c) (UInt64) -> Void = { debugEntryBreakpoint($0) }
        stopped(channel, Thread(syscall, 0), breakpoints: 1)
        stopped(channel, Thread(breakpoint, 0), breakpoints: 2)
    }

    /// The next exception on `channel`, which must come.
    static func next(_ channel: borrowing Handle, _ info: inout croi_exception_info_t) -> Handle {
        guard let exception = ObjectSuite.exception(on: channel, &info) else {
            check(false, "the thread stops")
            fatalError()
        }
        return exception
    }

    static func resume(_ exception: consuming Handle) {
        var handled = UInt32(CROI_EXCEPTION_STATE_HANDLED)
        check(Sys.call(CROI_SYS_OBJECT_SET_PROPERTY, exception.arg, UInt64(CROI_PROP_EXCEPTION_STATE),
                       Sys.address(&handled), 4) == 0, "resumed")
        _ = consume exception
    }

    static func watch(_ thread: borrowing Thread) {
        var regs = croi_thread_state_debug_regs_t()
        regs.dr.0 = debugEntrySelectorAddress()
        regs.dr7 = 1 | 3 << 16 | 1 << 18  // L0, read or write, 2 bytes
        check(Sys.call(CROI_SYS_THREAD_WRITE_STATE, thread.handle.arg, UInt64(CROI_THREAD_STATE_DEBUG_REGS),
                       Sys.address(&regs), UInt64(MemoryLayout<croi_thread_state_debug_regs_t>.size)) == 0,
              "a watchpoint on the selector")
    }

    /// Runs the probe: whether its #DB reported after the instruction
    /// after MOV SS (held over, as hardware does) or right after MOV SS.
    static func heldOver(_ channel: borrowing Handle, _ thread: consuming Thread) -> Bool {
        var info = croi_exception_info_t()
        var exception = next(channel, &info)
        check(info.type == UInt32(CROI_EXCP_SW_BREAKPOINT), "the probe's first breakpoint")
        watch(thread)
        resume(exception)
        exception = next(channel, &info)
        var held = false
        if info.type == UInt32(CROI_EXCP_HW_BREAKPOINT) {
            var registers = croi_thread_state_general_regs_t()
            check(Sys.call(CROI_SYS_THREAD_READ_STATE, thread.handle.arg, UInt64(CROI_THREAD_STATE_GENERAL_REGS),
                           Sys.address(&registers), UInt64(MemoryLayout<croi_thread_state_general_regs_t>.size)) == 0,
                  "the probe's registers")
            held = registers.rip == debugEntryProbeShadowAddress()
            check(held || registers.rip == debugEntryProbeMovedAddress(), "the probe's #DB after MOV SS or the instruction after")
            resume(exception)
            exception = next(channel, &info)
        }
        check(info.type == UInt32(CROI_EXCP_SW_BREAKPOINT), "the probe's second breakpoint")
        resume(exception)
        thread.join()
        return held
    }

    /// Answers `thread`'s `breakpoints` software breakpoints, arming the
    /// watchpoint at the first; it then exits.
    static func stopped(_ channel: borrowing Handle, _ thread: consuming Thread, breakpoints: Int) {
        for i in 0..<breakpoints {
            var info = croi_exception_info_t()
            let exception = next(channel, &info)
            check(info.type == UInt32(CROI_EXCP_SW_BREAKPOINT), "a software breakpoint, no #DB in user mode")
            if i == 0 { watch(thread) }
            resume(exception)
        }
        thread.join()
    }
}
#endif
