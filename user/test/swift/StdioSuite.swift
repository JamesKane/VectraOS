// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import TDNative

/// The floor's descriptors (system/sys/floor/stdio.c) within one process: a
/// pipe carries bytes in order, its ends see each other go, and a write to one
/// whose reader has gone raises a note. Nothing here depends on which thread
/// is asleep when: each outcome is the same either way.
enum StdioSuite {
    static func run() {
        service()
        contents()
        ends()
        reuse()
        closed()
        sleepingWriter()
        print("swift: stdio passed")
    }

    /// Descriptors no program uses by itself.
    static let readFd: Int32 = 40, writeFd: Int32 = 41

    static func pipe() { check(td_stdio_pipe(readFd, writeFd), "a pipe") }

    /// A program given no descriptors: stdin is empty, stdout the console's.
    static func service() {
        var byte: UInt8 = 0
        check(!td_stdio_has(0, nil) && !td_stdio_has(1, nil), "a service is given no descriptors")
        check(unsafe td_stdin_read(&byte, 1) == 0, "its stdin is empty")
        check(unsafe td_stdio_read_fd(0, &byte, 1) == -1, "and is no descriptor")
        check(Int64(unsafe td_stdio_put_fd(1, &byte, 1)), is: Int64(TD_STDIO_NONE), "nor is its stdout")
        check(!td_stdio_pipe(-1, 3), "a pipe with no number for an end")
    }

    /// Byte `i` of what the tests send.
    static func pattern(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: i &* 7 &+ i >> 8) }

    /// Writes the first `n` bytes of the pattern, `step` at a time: how the last write went.
    static func send(_ n: Int, step: Int) -> Int32 {
        guard let buffer = unsafe malloc(step) else { return TD_STDIO_NONE }
        defer { unsafe free(buffer) }
        var at = 0
        while at < n {
            let count = min(step, n - at)
            for i in 0..<count { unsafe buffer.storeBytes(of: pattern(at + i), toByteOffset: i, as: UInt8.self) }
            let result = unsafe td_stdio_put_fd(writeFd, buffer, UInt64(count))
            if result != TD_STDIO_OK { return result }
            at += count
        }
        return TD_STDIO_OK
    }

    /// Reads to the end, `step` at a time: how many bytes came, each the
    /// pattern's, or -1.
    static func receive(step: Int) -> Int {
        guard let buffer = unsafe malloc(step) else { return -1 }
        defer { unsafe free(buffer) }
        var at = 0
        while true {
            let n = Int(unsafe td_stdio_read_fd(readFd, buffer, UInt64(step)))
            if n <= 0 { return n < 0 ? -1 : at }
            for i in 0..<n where unsafe buffer.load(fromByteOffset: i, as: UInt8.self) != pattern(at + i) { return -1 }
            at += n
        }
    }

    /// Starts `body` on a thread, with `argument`; `join` gives what it returned.
    static func start(_ body: @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?, _ argument: Int) -> pthread_t {
        var thread: pthread_t = 0
        check(unsafe pthread_create(&thread, nil, body, UnsafeMutableRawPointer(bitPattern: argument)) == 0, "a thread")
        return thread
    }
    static func join(_ thread: pthread_t) -> Int {
        var result: UnsafeMutableRawPointer? = nil
        check(unsafe pthread_join(thread, &result) == 0, "the thread ends")
        return Int(bitPattern: result)
    }

    /// Bytes out are the bytes in, many times the ring, in writes and reads of
    /// sizes that share no boundary, and then the end.
    static func contents() {
        pipe()
        let writer = unsafe start({ n in
            let result = StdioSuite.send(Int(bitPattern: n), step: 777)
            td_stdio_close_fd(StdioSuite.writeFd)
            return unsafe UnsafeMutableRawPointer(bitPattern: Int(result) + 1)
        }, 100_000)
        check(Int64(receive(step: 501)), is: 100_000, "what was written is read, in order")
        check(join(writer) == 1, "and every write went well")
        check(receive(step: 8) == 0, "the end is the end again")
        td_stdio_close_fd(readFd)
        check(!td_stdio_has(readFd, nil) && !td_stdio_has(writeFd, nil), "both numbers are free")
    }

    /// The end comes after the data, and also when the ring had no room for its mark.
    static func ends() {
        for n in [0, 1, 248, 16 * 248] {
            pipe()
            check(send(n, step: max(n, 1)) == TD_STDIO_OK, "a write that fits")
            td_stdio_close_fd(writeFd)
            check(Int64(receive(step: 100)), is: Int64(n), "what was written before the end, then the end")
            td_stdio_close_fd(readFd)
        }
        pipe()
        var byte: UInt8 = 1
        td_stdio_end_fd(writeFd)
        check(Int64(unsafe td_stdio_put_fd(writeFd, &byte, 1)), is: Int64(TD_STDIO_NONE), "nothing is written after the end")
        check(unsafe td_stdio_read_fd(readFd, &byte, 1) == 0, "an end mark alone ends it")
        check(Int64(unsafe td_stdio_put_fd(readFd, &byte, 1)), is: Int64(TD_STDIO_NONE), "a reading end isn't written")
        check(unsafe td_stdio_read_fd(writeFd, &byte, 1) == -1, "nor a writing end read")
        td_stdio_close_fd(writeFd)
        td_stdio_close_fd(readFd)
    }

    /// The table's entries come back, whichever end closes first, and what a
    /// pipe left behind doesn't reach the next in its place.
    static func reuse() {
        for i in 0..<200 {
            pipe()
            check(send(10, step: 10) == TD_STDIO_OK, "a write to a new pipe")
            td_stdio_close_fd(i % 2 == 0 ? readFd : writeFd)
            if i % 2 == 0 {
                td_stdio_close_fd(writeFd)
            } else {
                check(receive(step: 64) == 10, "and its read")
                td_stdio_close_fd(readFd)
            }
        }
        // As many as there are entries, then one too many.
        for i in 0..<16 { check(td_stdio_pipe(Int32(100 + 2 * i), Int32(101 + 2 * i)), "a pipe") }
        check(!td_stdio_pipe(readFd, writeFd), "a seventeenth pipe is refused")
        for i in 0..<32 { td_stdio_close_fd(Int32(100 + i)) }
        pipe()
        td_stdio_close_fd(readFd)
        td_stdio_close_fd(writeFd)
    }

    // What the handler was told.
    nonisolated(unsafe) static var notes = 0
    nonisolated(unsafe) static var right = true

    static func same(_ text: UnsafePointer<CChar>?, _ want: StaticString) -> Bool {
        guard let text = unsafe text else { return false }
        for i in 0..<want.utf8CodeUnitCount where unsafe UInt8(bitPattern: text[i]) != want.utf8Start[i] { return false }
        return unsafe text[want.utf8CodeUnitCount] == 0
    }

    /// A write whose reader has gone, at once and with room in the ring: what
    /// was written before was no error, and the note comes to the handler,
    /// once a write, in which a further one isn't raised again.
    static func closed() {
        check(unsafe td_notify { text in
            StdioSuite.notes += 1
            StdioSuite.right = unsafe StdioSuite.right && StdioSuite.same(text, "sys: write on closed pipe")
            var byte: UInt8 = 0
            StdioSuite.right = unsafe StdioSuite.right && !td_stdio_write_fd(StdioSuite.writeFd, &byte, 1)
            return true
        }, "a note handler")
        check(!(unsafe td_notify { _ in false }), "a second is refused")
        var byte: UInt8 = 7
        pipe()
        check(unsafe td_stdio_write_fd(writeFd, &byte, 1) && notes == 0, "a write before the reader goes")
        td_stdio_close_fd(readFd)
        check(Int64(unsafe td_stdio_put_fd(writeFd, &byte, 1)), is: Int64(TD_STDIO_CLOSED), "one after it has gone")
        check(notes == 0, "which this call only says")
        check(!(unsafe td_stdio_write_fd(writeFd, &byte, 1)), "a program's write fails")
        check(notes == 1 && right, "and raised one note, whose handler took it")
        td_stdio_close_fd(writeFd)
        check(!(unsafe td_stdio_write_fd(writeFd, &byte, 1)) && notes == 1, "no descriptor is no closed pipe")
    }

    /// A writer with more than the ring holds ends with its reader, asleep or
    /// about to be.
    static func sleepingWriter() {
        for round in 0..<50 {
            pipe()
            let writer = unsafe start({ n in
                unsafe UnsafeMutableRawPointer(bitPattern: Int(StdioSuite.send(Int(bitPattern: n), step: 1000)) + 10)
            }, 50_000)
            var byte: UInt8 = 0
            if round % 2 == 0 { check(unsafe td_stdio_read_fd(readFd, &byte, 1) == 1, "the writer has begun") }
            td_stdio_close_fd(readFd)
            check(Int64(join(writer)) - 10, is: Int64(TD_STDIO_CLOSED), "its writer finds it closed")
            td_stdio_close_fd(writeFd)
        }
    }
}
