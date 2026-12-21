// [BM] logprobe: the console's `kprint`: the log as text from its oldest line kept. One read, which returns at once because the log has text, must
// be lines as the screen shows them (`[sssss.mmm] text`) and include this boot's own (`athanor: launcher`); a second connection reads it again from
// the start (each reader has its own place).
import FDIO
import IPC
import Node

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failedChecks = 0
func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failedChecks += 1; Log.write("athanor: logprobe: FAILED \(name)\n") }
}
func has(_ bytes: [UInt8], _ word: String) -> Bool {
    let w = Array(word.utf8)
    if w.isEmpty || bytes.count < w.count { return false }
    var i = 0
    while i + w.count <= bytes.count { if Array(bytes[i..<(i + w.count)]) == w { return true }; i += 1 }
    return false
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    do throws(Status) {
        let started = try Startup.run(at: startup)
        var i = 0
        while i < started.names.count {
            if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try FS.mount(started.names[i], h) }
            i += 1
        }
        var first: [UInt8] = []
        if let fd = try? FS.open("/mnt/console/kprint"), let bytes = try? FS.read(fd, max: 4096) { first = bytes }
        check("a read returns text", first.count > 0)
        check("lines begin with their time", first.count > 12 && first[0] == UInt8(ascii: "[") && first[6] == UInt8(ascii: "."))
        check("it holds this boot's lines", has(first, "athanor:"))
        var second: [UInt8] = []
        if let fd = try? FS.open("/mnt/console2/kprint"), let bytes = try? FS.read(fd, max: 4096) { second = bytes }
        check("a second connection starts from the oldest line too", second.count > 0 && Array(second.prefix(12)) == Array(first.prefix(12)))
        Log.write("athanor: logprobe: \(passed) of \(passed + failedChecks) checks passed\n")
        Process.exit(code: failedChecks == 0 ? 0 : 1)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
