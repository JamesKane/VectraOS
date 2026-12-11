import CroiRuntime

#if arch(x86_64)
@_extern(c, "debug_entry_selector_address") func debugEntrySelectorAddress() -> UInt64
@_extern(c, "debug_entry_syscall") func debugEntrySyscall(_ argument: UInt64)
@_extern(c, "debug_entry_breakpoint") func debugEntryBreakpoint(_ argument: UInt64)

/// amd64's #DB at a kernel entry (CVE-2018-8897; review, wave 4): a thread
/// whose debugger put a watchpoint on a selector loads SS from it, then
/// enters the kernel with SYSCALL or INT3. The #DB that MOV SS left
/// pending arrives at the entry's first instruction, in ring 0 on the
/// user's rsp and GS; the kernel takes it on its own stack and goes on.
/// Before, it pushed its frame where user space pointed rsp (with SMAP a
/// double fault, the kernel down). DebugEntrySuite.c has the instructions.
enum DebugEntryChecks {
    static func run() {
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, UInt64(td_runtime_process_self), 0, Sys.address(&raw)) == 0,
              "this process's exception channel")
        let channel = Handle(adopting: raw)
        let syscall: @convention(c) (UInt64) -> Void = { debugEntrySyscall($0) }
        let breakpoint: @convention(c) (UInt64) -> Void = { debugEntryBreakpoint($0) }
        stopped(channel, Thread(syscall, 0), breakpoints: 1)
        stopped(channel, Thread(breakpoint, 0), breakpoints: 2)
    }

    /// Answers `thread`'s `breakpoints` software breakpoints, arming the
    /// watchpoint at the first; it then exits.
    static func stopped(_ channel: borrowing Handle, _ thread: consuming Thread, breakpoints: Int) {
        for i in 0..<breakpoints {
            var info = croi_exception_info_t()
            guard let exception = ObjectSuite.exception(on: channel, &info) else {
                return check(false, "the thread stops at its breakpoint")
            }
            check(info.type == UInt32(CROI_EXCP_SW_BREAKPOINT), "a software breakpoint, no #DB in user mode")
            if i == 0 {
                var regs = croi_thread_state_debug_regs_t()
                regs.dr.0 = debugEntrySelectorAddress()
                regs.dr7 = 1 | 3 << 16 | 1 << 18  // L0, read or write, 2 bytes
                check(Sys.call(CROI_SYS_THREAD_WRITE_STATE, thread.handle.arg, UInt64(CROI_THREAD_STATE_DEBUG_REGS),
                               Sys.address(&regs), UInt64(MemoryLayout<croi_thread_state_debug_regs_t>.size)) == 0,
                      "a watchpoint on the selector")
            }
            var handled = UInt32(CROI_EXCEPTION_STATE_HANDLED)
            check(Sys.call(CROI_SYS_OBJECT_SET_PROPERTY, exception.arg, UInt64(CROI_PROP_EXCEPTION_STATE),
                           Sys.address(&handled), 4) == 0, "resumed")
            _ = consume exception
        }
        thread.join()
    }
}
#endif
