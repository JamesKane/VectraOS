// SPDX-License-Identifier: BSD-3-Clause

// What Sys stands on in a program on the floor (system/sys/floor, every
// croi_user_program): the floor's heap, threads, handle table, log level
// and end, through td_floor.h and td_native.h. The program's `main` runs
// with all of it ready, so there is nothing to start.

import TDFloor
import TDNative

// MARK: the heap (the floor's, whose C names Swift's own allocations use)

@_extern(c, "malloc") public func malloc(_ n: Int) -> UnsafeMutableRawPointer?
@_extern(c, "free") public func free(_ p: UnsafeMutableRawPointer?)

// MARK: the program

/// Its Domain and the SchedContext its threads run on, which stay the floor's.
var ownDomain: UInt64 { td_runtime_domain }
var ownSched: UInt64 { td_runtime_sched }
/// Which start of its service this is: a number among the block's handles.
var ownEpoch: UInt64 { td_startup_peek(HandleType.info(HandleType.epoch)) }

/// Ends the program: the exit handlers, then stdout written out.
func endProgram(_ code: UInt64) -> Never { td_exit(Int64(bitPattern: code)) }

/// Ends a program that failed: `line` to its standard error, else its
/// output, else, with neither, the log; `why` is its status (exits(3)), its
/// code 1.
func failProgram(_ why: String, _ line: String) -> Never {
    var text = line
    if unsafe td_stdio_has(2, nil) || td_stdio_has(1, nil) {
        _ = unsafe text.withUTF8 { unsafe td_stderr_write($0.baseAddress!, $0.count) }
    } else {
        Log.write(line)
    }
    // A text that is empty or a number would be read as a code.
    var words = false
    for b in why.utf8 where b < 0x30 || b > 0x39 { words = true }
    guard words else { endProgram(1) }
    unsafe why.withCString { unsafe td_exits($0) }
}

/// The lowest severity it writes: LOG's, which the floor read.
var logLevel: UInt8 {
    get { td_log_level() }
    set { td_log_set_level(newValue) }
}

/// Starts `entry(arg)` on a thread with a stack of the floor's (256 KiB),
/// which it unmaps as it ends; the thread's handle, or 0. The floor says
/// how large: `pages` is for backend/bare.
public func startThread(_ entry: @convention(c) (UInt64) -> Void, _ arg: UInt64, pages: UInt64 = 0) -> UInt64 {
    var thread: UInt64 = 0
    // (A C `uintptr_t` is Swift's UInt, the same 64 bits.)
    let start = unsafe unsafeBitCast(entry, to: (@convention(c) (UInt) -> Void).self)
    return unsafe td_thread_start(&thread, start, UInt(arg)) == 0 ? thread : 0
}

// MARK: the startup block, as the floor keeps it

/// Whether `info` is a number's: the epoch.
func isNumber(_ info: UInt32) -> Bool { info == HandleType.info(HandleType.epoch) }

func inheritedTake(_ info: UInt32) -> UInt64 { isNumber(info) ? 0 : td_startup_take(info) }

func inheritedInfos() -> [UInt32] {
    var out: [UInt32] = []
    for i in 0..<td_startup_count() {
        let info = td_startup_info(i)
        if info != 0, !isNumber(info) { out.append(info) }
    }
    return out
}

func inheritedStartup() -> Startup {
    let s = Startup()
    s.inherits = true
    var count: Int32 = 0
    unsafe s.args = strings(td_argv(&count), Int(count))
    unsafe s.names = strings(td_startup_names(&count), Int(count))
    unsafe s.environment = strings(environ, .max)
    unsafe s.directory = string(td_startup_directory())
    return s
}

/// A C string's, built in a loop (the arm64 short-String rule).
func string(_ text: UnsafePointer<CChar>) -> String {
    var bytes: [UInt8] = []
    while unsafe text[bytes.count] != 0 { bytes.append(UInt8(bitPattern: unsafe text[bytes.count])) }
    return String(decoding: bytes, as: UTF8.self)
}

/// Up to `count` strings of a null-ended table.
func strings(_ table: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, _ count: Int) -> [String] {
    var out: [String] = []
    guard let table = unsafe table else { return out }
    while out.count < count, let entry = unsafe table[out.count] {
        out.append(unsafe string(entry))
    }
    return out
}
