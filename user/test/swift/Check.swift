// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime

/// One check: a pass is silent; a failure is said at ERROR (which check,
/// where, and the notes kept) and ends the run.
func check(_ condition: Bool, _ name: StaticString, file: StaticString = #fileID, line: UInt = #line) {
    guard condition else { Failure.end(name, file, line, nil) }
}

/// A check of a value, a status most often: a failure also says what came
/// and what was wanted.
func check(_ got: Int64, is want: Int64, _ name: StaticString, file: StaticString = #fileID, line: UInt = #line) {
    guard got == want else { Failure.end(name, file, line, (got, want)) }
}

/// A value to say if a later check fails, and only then: the last four
/// are kept.
func note(_ name: StaticString, _ value: Int64) {
    Failure.names[Failure.noted % Failure.kept] = name
    Failure.values[Failure.noted % Failure.kept] = value
    Failure.noted += 1
}

/// How a failed check is announced. Lines are built in a fixed buffer, in
/// loops: no allocation, and no String made in a closure.
private enum Failure {
    static var kept: Int { 4 }
    nonisolated(unsafe) static var names = InlineArray<4, StaticString>(repeating: "")
    nonisolated(unsafe) static var values = InlineArray<4, Int64>(repeating: 0)
    nonisolated(unsafe) static var noted = 0

    struct Line {
        var bytes = InlineArray<200, UInt8>(repeating: 0)
        var count = 0

        mutating func byte(_ b: UInt8) {
            guard count < bytes.count else { return }
            bytes[count] = b
            count += 1
        }

        mutating func text(_ s: StaticString) {
            for i in 0..<s.utf8CodeUnitCount { byte(unsafe s.utf8Start[i]) }
        }

        /// The last part of `#fileID`.
        mutating func base(_ s: StaticString) {
            var start = 0
            for i in 0..<s.utf8CodeUnitCount where unsafe s.utf8Start[i] == UInt8(ascii: "/") { start = i + 1 }
            for i in start..<s.utf8CodeUnitCount { byte(unsafe s.utf8Start[i]) }
        }

        mutating func number(_ value: Int64) {
            if value < 0 { byte(UInt8(ascii: "-")) }
            var digits = InlineArray<20, UInt8>(repeating: 0)
            var rest = value.magnitude
            var n = 0
            repeat {
                digits[n] = UInt8(ascii: "0") + UInt8(truncatingIfNeeded: rest % 10)
                rest /= 10
                n += 1
            } while rest != 0
            while n > 0 {
                n -= 1
                byte(digits[n])
            }
        }

        func say() {
            var copy = bytes
            withUnsafeBytes(of: &copy) { unsafe td_log_write(TD_LOG_ERROR, $0.baseAddress, count) }
        }
    }

    static func end(_ name: StaticString, _ file: StaticString, _ line: UInt, _ values_: (got: Int64, want: Int64)?) -> Never {
        td_log_set_level(TD_LOG_TRACE)  // a failure is said whatever level the suite left
        var i = noted > kept ? noted - kept : 0
        while i < noted {
            var l = Line()
            l.text("swift: note: ")
            l.text(names[i % kept])
            l.text(" = ")
            l.number(values[i % kept])
            l.say()
            i += 1
        }
        var l = Line()
        l.text("swift: FAILED: ")
        l.base(file)
        l.byte(UInt8(ascii: ":"))
        l.number(Int64(truncatingIfNeeded: line))
        l.text(": ")
        l.text(name)
        if let values_ {
            l.text(": got ")
            l.number(values_.got)
            l.text(", want ")
            l.number(values_.want)
        }
        l.say()
        td_exit(1)
    }
}
