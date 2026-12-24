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
        let names = (try? FDIO.names(in: "/mnt/plumb")) ?? []
        for n in ["send", "rules", "edit", "man", "web", "mail", "image"] { check("lists \(n)", names.contains(n)) }
        let rules = (try? FDIO.open("/mnt/plumb/rules", flags: OpenFlags.readOnly).get()).flatMap { try? FDIO.read($0, max: 4096) } ?? []
        check("rules read", has(rules, "plumb to edit"))

        // No reader on `man` and nothing to start: the send is refused.
        var refused = false
        do throws(Errno) { try FDIO.tell("/mnt/plumb/send", message("man", "guide(6)")) } catch { refused = true }
        check("send with no reader is refused", refused)
        var malformed = false
        do throws(Errno) { try FDIO.tell("/mnt/plumb/send", Array("not a message".utf8)) } catch { malformed = true }
        check("a malformed message is refused", malformed)

        // A reader on the second mount; the send retries until the plumber has it registered.
        let box = Box()
        let reader = try Thread.spawn {
            if let fd = try? FDIO.open("/mnt/plumb2/man", flags: OpenFlags.readOnly).get(), let bytes = try? FDIO.read(fd, max: 4096) { box.text = bytes }
            box.done = true
        }
        var sent = false
        var tries = 0
        while !sent && tries < 2000 {
            do throws(Errno) { try FDIO.tell("/mnt/plumb/send", message("man", "guide(6)")); sent = true } catch { sleep(until: Clock.monotonic() + 2_000_000) }
            tries += 1
        }
        check("send reaches a reader", sent)
        var waited = 0
        while !box.done && waited < 5000 { sleep(until: Clock.monotonic() + 2_000_000); waited += 1 }
        check("the reader got the message", has(box.text, "guide(6)") && has(box.text, "man"))
        _ = reader.release()

        // A rule added by writing `rules` makes its port.
        do throws(Errno) {
            try FDIO.tell("/mnt/plumb/rules", Array("type is text\ndata matches 'zzz+'\nplumb to zport\n".utf8))
        } catch { check("rules append", false) }
        check("a new rule makes its port", ((try? FDIO.names(in: "/mnt/plumb")) ?? []).contains("zport"))
        var bad = false
        do throws(Errno) { try FDIO.tell("/mnt/plumb/rules", Array("plumb to\n".utf8)) } catch { bad = true }
        check("a bad rule is refused", bad)

        // A rule that starts a program: `client`'s message waits for the program to open the port, and dd shows it on the console (its attribute
        // line is a line of its own, and its data ends one, so that no other line follows it); `start`'s is dropped; and one that isn't there is refused.
        let held = Array("probe\nzclient\n/\ntext\nnote=zclient-held\n8\nzclient\n".utf8)
        let rule = "type is text\ndata matches 'zclient[^ ]*'\nplumb to zclient\nplumb client dd -if /mnt/plumb/zclient -ibs \(held.count) -count 1 -quiet 1\n"
            + "\ntype is text\ndata matches 'zstart'\nplumb to zstart\nplumb start date\n"
            + "\ntype is text\ndata matches 'znone'\nplumb to znone\nplumb client no-such-program\n"
        do throws(Errno) {
            try FDIO.tell("/mnt/plumb/rules", Array(rule.utf8))
            try FDIO.tell("/mnt/plumb/send", held)
            check("a client rule starts its program", true)
            try FDIO.tell("/mnt/plumb/send", message("zstart", "zstart"))
            check("a start rule starts its program", true)
        } catch { check("rules that start programs", false) }
        var none = false
        do throws(Errno) { try FDIO.tell("/mnt/plumb/send", message("znone", "znone")) } catch { none = true }
        check("a program that is not there is refused", none)

        Log.write("athanor: plumbprobe: \(passed) of \(passed + failedChecks) checks passed\n")
        Process.exit(code: failedChecks == 0 ? 0 : 1)
    } catch { Process.exit(code: 0xe000 | UInt64(error.rawValue)) }
}
