// [BM] plumbprobe: the plumber over its tree, as a client: the ports and files its rules name, a refused send, a message delivered to a reader on
// another connection (the reader is a thread, the sender retries until the reader is registered), and a rule added by writing `rules`.
import FDIO
import IPC
import Node

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failedChecks = 0
func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failedChecks += 1; Log.write("athanor: plumbprobe: FAILED \(name)\n") }
}
func has(_ bytes: [UInt8], _ word: String) -> Bool {
    let w = Array(word.utf8)
    if w.isEmpty || bytes.count < w.count { return false }
    var i = 0
    while i + w.count <= bytes.count { if Array(bytes[i..<(i + w.count)]) == w { return true }; i += 1 }
    return false
}
final class Box: @unchecked Sendable { var text: [UInt8] = []; var done = false }

func message(_ port: String, _ data: String) -> [UInt8] {
    Array("probe\n\(port)\n/\ntext\n\n\(data.utf8.count)\n\(data)".utf8)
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
        let names = (try? FS.list("/mnt/plumb")) ?? []
        for n in ["send", "rules", "edit", "man", "web", "mail", "image"] { check("lists \(n)", names.contains(n)) }
        let rules = (try? FS.open("/mnt/plumb/rules")).flatMap { try? FS.read($0, max: 4096) } ?? []
        check("rules read", has(rules, "plumb to edit"))

        // No reader on `man` and nothing to start: the send is refused.
        var refused = false
        do throws(FSError) { try FS.writeNode("/mnt/plumb/send", message("man", "guide(6)")) } catch { refused = true }
        check("send with no reader is refused", refused)
        var malformed = false
        do throws(FSError) { try FS.writeNode("/mnt/plumb/send", Array("not a message".utf8)) } catch { malformed = true }
        check("a malformed message is refused", malformed)

        // A reader on the second mount; the send retries until the plumber has it registered.
        let box = Box()
        let reader = try Thread.spawn {
            if let fd = try? FS.open("/mnt/plumb2/man"), let bytes = try? FS.read(fd, max: 4096) { box.text = bytes }
            box.done = true
        }
        var sent = false
        var tries = 0
        while !sent && tries < 2000 {
            do throws(FSError) { try FS.writeNode("/mnt/plumb/send", message("man", "guide(6)")); sent = true } catch { sleep(until: Clock.monotonic() + 2_000_000) }
            tries += 1
        }
        check("send reaches a reader", sent)
        var waited = 0
        while !box.done && waited < 5000 { sleep(until: Clock.monotonic() + 2_000_000); waited += 1 }
        check("the reader got the message", has(box.text, "guide(6)") && has(box.text, "man"))
        _ = reader.release()

        // A rule added by writing `rules` makes its port.
        do throws(FSError) {
            try FS.writeNode("/mnt/plumb/rules", Array("type is text\ndata matches 'zzz+'\nplumb to zport\n".utf8))
        } catch { check("rules append", false) }
        check("a new rule makes its port", ((try? FS.list("/mnt/plumb")) ?? []).contains("zport"))
        var bad = false
        do throws(FSError) { try FS.writeNode("/mnt/plumb/rules", Array("plumb to\n".utf8)) } catch { bad = true }
        check("a bad rule is refused", bad)

        Log.write("athanor: plumbprobe: \(passed) of \(passed + failedChecks) checks passed\n")
        Process.exit(code: failedChecks == 0 ? 0 : 1)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
