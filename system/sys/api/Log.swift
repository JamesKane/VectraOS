// SPDX-License-Identifier: BSD-3-Clause

// Log: lines to the console (log_write; the domain needs the LOG
// authority). `write` puts bytes as they are; `error`, `warning`, `info`,
// `debug` and `trace` take the line as an autoclosure, so a line below the
// process's level is never built, and write it as one line, WARNING and
// above marked `W>` and `E>`.

public enum Log {
    /// A severity, as log.h numbers it.
    public enum Severity {
        public static let trace: UInt8 = 0x10
        public static let debug: UInt8 = 0x20
        public static let info: UInt8 = 0x30
        public static let warning: UInt8 = 0x40
        public static let error: UInt8 = 0x50
    }

    /// The lowest severity this process writes; lower ones take no record.
    public static var level: UInt8 {
        get { logLevel }
        set { logLevel = newValue }
    }

    /// Sets the level a program starts at: a release build has nothing below INFO.
    public static func start(at severity: UInt8) {
        #if CROI_DEBUG
        level = severity
        #else
        level = max(severity, Severity.info)
        #endif
    }

    /// Whether a line of `severity` is written.
    public static func enabled(_ severity: UInt8) -> Bool { severity >= level }

    public static func write(_ text: StaticString) { log(text) }
    /// Writes a String's bytes (the caller ends a line with its newline), at most 256 bytes a call. A longer text is cut after its last line end
    /// that fits, so another core's line comes between two lines and not inside one; only a line over 256 bytes is cut inside.
    public static func write(_ text: String) {
        var t = text
        t.withUTF8 { b in
            guard let base = b.baseAddress else { return }
            var at = 0
            while at < b.count {
                var n = min(256, b.count - at)
                if at + n < b.count {
                    var end = n
                    while end > 0, b[at + end - 1] != 0x0a { end -= 1 }
                    if end > 0 { n = end }
                }
                _ = sys(Call.logWrite, UInt64(UInt(bitPattern: base + at)), UInt64(n))
                at += n
            }
        }
    }

    public static func error(_ text: @autoclosure () -> String) { line(Severity.error, text) }
    public static func warning(_ text: @autoclosure () -> String) { line(Severity.warning, text) }
    public static func info(_ text: @autoclosure () -> String) { line(Severity.info, text) }
    /// Nothing in a release build (no CROI_DEBUG): the line is never built.
    public static func debug(_ text: @autoclosure () -> String) {
        #if CROI_DEBUG
        line(Severity.debug, text)
        #endif
    }
    public static func trace(_ text: @autoclosure () -> String) {
        #if CROI_DEBUG
        line(Severity.trace, text)
        #endif
    }

    static func line(_ severity: UInt8, _ text: () -> String) {
        guard enabled(severity) else { return }
        let mark = severity >= Severity.error ? "E> " : severity >= Severity.warning ? "W> " : ""
        write(mark + text() + "\n")
    }
}
