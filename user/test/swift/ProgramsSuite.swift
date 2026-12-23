// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// Programs a service starts, as the launcher has them: named in
/// trace/procs while they run and gone once they have ended, their faults
/// recorded, those they start themselves too; and what it refuses to take.
enum ProgramsSuite {
    static func run() {
        guard let image = StartedProgram.Image() else { return check(false, "the boot image") }
        check(ProgramCall.launcher != 0, "a service is given a handle to the launcher")
        listed(image)
        below(image)
        faulted(image)
        refused(image)
        pages()
        print("swift: programs passed")
    }

    static func text(_ path: String) -> String {
        guard var file = try? Namespace.process?.open(path), let text = try? file.readText() else { return "" }
        return text
    }

    /// Whether some line of `text` is `line`.
    static func has(_ text: String, _ line: String) -> Bool {
        for l in text.utf8.split(separator: 0x0A) where l.elementsEqual(line.utf8) { return true }
        return false
    }

    static func named(_ number: UInt64) -> Bool { has(text("/svc/launcher/trace/procs"), "process \(number) \(number) programstest") }

    /// Until `condition`, which no event tells; the run's limit bounds it.
    static func until(_ condition: () -> Bool) { while !condition() { sleep(until: Clock.monotonic() + 10_000_000) } }

    static func listed(_ image: StartedProgram.Image) {
        guard let child = image.start("waits") else { return check(false, "a program starts") }
        let number = child.number
        check(child.says(1) == ["\(number)"], "its number is the same to itself")
        check(named(number), "trace/procs names it")
        var mapped = false
        let start = "map \(number) 0x"
        for l in text("/svc/launcher/trace/procs").utf8.split(separator: 0x0A) where l.starts(with: start.utf8) { mapped = true }
        check(mapped, "and says where its code is")
        check(Int64(child.kill()), is: 9, "it is ended")
        check(!named(number), "and is named no longer")
    }

    /// What a program starts is the launcher's to know too, and ends with it (the kernel ends what a domain made).
    static func below(_ image: StartedProgram.Image) {
        guard let child = image.start("starts") else { return check(false, "a program starts") }
        let said = child.says(2)
        guard said.count == 2, let its = UInt64(said[1]) else { return check(false, "a program starts another") }
        check(named(child.number) && named(its), "both are named")
        _ = child.kill()
        until { !named(its) }
    }

    static func faulted(_ image: StartedProgram.Image) {
        guard let child = image.start("faults") else { return check(false, "a program starts") }
        let number = child.number
        check(child.program.exitCode() == 0xfa17_0000_0000_0010, "a fault ends it with the code its starter knows")
        var recorded = false
        for w in text("/svc/launcher/crash").utf8.split(separator: 0x20) where w.elementsEqual("pid=\(number)".utf8) { recorded = true }
        check(recorded, "and is recorded")
        check(!named(number), "it is named no longer")
        // The endpoint goes on taking both kinds of call.
        guard let next = image.start("waits") else { return check(false, "a program starts after it") }
        check(named(next.number), "and is named")
        _ = next.kill()
    }

    static let other = Array("bin/other".utf8)

    static func refused(_ image: StartedProgram.Image) {
        // Itself: a program's handle to its own domain has no GRANT, so it can't be sent.
        check(ProgramCall.tell(Process.own, other, []) == nil, "a program can't tell of itself")
        // One told of already, by whoever has a handle to it.
        guard let child = image.start("waits") else { return check(false, "a program starts") }
        check(ProgramCall.tell(child.program.domain, other, []) == nil, "nor of one twice")
        check(named(child.number), "which stays what it was")
        // A number that is a domain's in another program's table, or none's, names nothing here.
        check(ProgramCall.tell(child.program.domain &+ 0x1_0000, other, []) == nil, "nor of a handle it hasn't got")
        _ = child.kill()
        check(ProgramCall.tell(child.program.domain, other, []) == nil, "nor of one that has ended")
        // Something that isn't a domain, and calls that aren't this one.
        guard let signal = try? Signal.create(), let page = try? Memory.create(pages: 1) else { return check(false, "a signal") }
        check(call(ProgramCall.tag, [signal.raw, page.raw]) != 0, "a signal is no program")
        check(call(ProgramCall.tag, [page.raw]) != 0, "nor is one handle a call")
        check(call(77, [signal.raw, page.raw]) != 0, "nor is there another call")
    }

    /// The tag a call with copies of `handles` is answered with.
    static func call(_ tag: UInt64, _ handles: [UInt64]) -> UInt64 {
        var m = Message()
        var i = 0
        while i < handles.count { m[i] = handles[i]; i += 1 }
        m.count = handles.count
        m.handleCount = handles.count
        let to = Handle(raw: ProgramCall.launcher)
        let answer = (try? Endpoint.call(to, tag: tag, &m)) ?? ~0
        _ = to.release()  // borrowed
        return answer
    }

    /// The page that says what a program is: its own words back, and nothing of a page that isn't one.
    static func pages() {
        let code = [LoadedCode(base: 4096, size: 12, offset: 0, name: "bin/a b"), LoadedCode(base: ~0, size: 1, offset: 7, name: "lib/c")]
        guard let back = ProgramCall.parse(ProgramCall.page(Array("bin/a\nb".utf8), code)) else { return check(false, "a page is read back") }
        check(back.name == "bin/a_b" && back.code.count == 2, "its name is one word")
        check(back.code[0].name == "bin/a_b" && back.code[1].base == ~0 && back.code[1].offset == 7, "and its code")
        check(ProgramCall.parse([]) == nil && ProgramCall.parse([0, 0, 0, 0, 65]) == nil, "an empty page is refused")
        check(ProgramCall.parse([9, 0, 0, 0, 65]) == nil, "and one shorter than it says")
        check(ProgramCall.parse(Array("\u{8}\0\0\0a\n1 2 3 b\n".utf8))?.code.isEmpty == true, "a line cut short is left out")
    }
}
