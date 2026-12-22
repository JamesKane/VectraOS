// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// cs, factotum, 9gate and the swarm service, together. The machine is
/// both nodes: what it dials at 10.0.2.100 port 7564 the host sends back to
/// its own port 564, so an import of 9gate's goes out through the network
/// and comes in at its own listener, each end's handshake run by factotum.
enum NamesSuite {
    /// This node by the address the host sends back.
    static var address: String { "tcp!10.0.2.100!7564" }

    static func run() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        while (ns.readText("/net/ndb") ?? "").isEmpty { sleep(until: Clock.monotonic() + 20_000_000) }
        names(ns)
        let key = trimmed(ns.readText("/svc/9gate/key") ?? "")
        check(key.utf8.count == 64, "the node's key")
        refused(ns)
        member(ns, key)
        imported(ns, "9P over Noise IK, a key given", ["import", address, key, "given"], "given")
        // Without a key, 9gate asks cs for the member's.
        imported(ns, "9P over Noise IK, the member's key", ["import", "tcp!self!7564", "named"], "named")
        print("swift: names passed")
    }

    /// cs's answers from the database and for an address as it is.
    static func names(_ ns: Namespace) {
        check(same(ask(ns, "tcp!qemu-echo!echo"), "/net/tcp/clone 10.0.2.100!7"), "cs: a name and a service")
        check(same(ask(ns, "tcp!10.0.2.100!7564"), "/net/tcp/clone 10.0.2.100!7564"), "cs: an address")
        check(ask(ns, "tcp!qemu-echo!nosuchservice") == nil, "cs: a service there isn't")
        check((try? ns.open("/net/dns")) != nil, "dns: its file, after the stack's")
    }

    /// An import from a node that nothing lets in: no reply, so a failure.
    static func refused(_ ns: Namespace) {
        let key = trimmed(ns.readText("/svc/9gate/key") ?? "")
        command(ns, "/svc/9gate/ctl", "listen tcp!*!564 /net")
        wait(ns, "listen tcp!*!564 /net ", "listening", "9gate listens")
        command(ns, "/svc/9gate/ctl", "import \(address) \(key) stranger")
        let state = settled(ns, "import stranger \(address) ")
        check(starts(state, "failed:"), "a caller 9gate doesn't trust")
    }

    /// This node as a swarm of one, named `self`: the service takes the
    /// file, knows itself in it, and cs reads it.
    static func member(_ ns: Namespace, _ key: String) {
        check(ns.writeText("/svc/swarm/file", "not=a\n") == false, "swarm: a file with no member's key")
        command(ns, "/svc/swarm/file", "sys=self ip=10.0.2.100 key=\(key) roles=cpu\n")
        check(has(ns.readText("/svc/swarm/status") ?? "", "node self roles cpu"), "swarm: this node's roles")
        check(same(ask(ns, "tcp!self!9fs"), "/net/tcp/clone 10.0.2.100!564"), "cs: a member")
        check(same(ns.ndbValue(sys: "self", attr: "key"), key), "cs: a member's key")
    }

    /// An import, and a file read through it and beside it.
    static func imported(_ ns: Namespace, _ name: StaticString, _ words: [String], _ at: String) {
        command(ns, "/svc/9gate/ctl", words.joined(separator: " "))
        let state = settled(ns, "import \(at) \(words[1]) ")
        if !same(state, "ready") { print("namestest: \(at): \(state)") }
        check(same(state, "ready"), name)
        let here = ns.readText("/net/ndb"), there = ns.readText("/svc/9gate/n/\(at)/ndb")
        check(here != nil && same(there, here ?? ""), name)
        check((try? ns.open("/svc/9gate/n/\(at)/nosuchfile")) == nil, name)
    }

    /// cs's first answer; nil if it refuses.
    static func ask(_ ns: Namespace, _ question: String) -> String? {
        guard var cs = try? ns.open("/net/cs"), (try? cs.writeText(question)) != nil,
              let answer = try? cs.read(offset: 0, max: 256)
        else { return nil }
        return String(decoding: answer, as: UTF8.self)
    }

    static func command(_ ns: Namespace, _ path: String, _ line: String) {
        if ns.writeText(path, line) { return }
        print("namestest: \(path) refuses \(line)")
        check(false, "a command")
    }

    /// 9gate's status line that starts with `line`, what comes after that.
    static func state(_ ns: Namespace, _ line: String) -> String {
        for l in (ns.readText("/svc/9gate/status") ?? "").utf8.split(separator: 0x0A) {
            if l.starts(with: line.utf8) { return String(decoding: l.dropFirst(line.utf8.count), as: UTF8.self) }
        }
        return ""
    }

    static func settled(_ ns: Namespace, _ line: String) -> String {
        while true {
            let s = state(ns, line)
            if !s.isEmpty, !same(s, "dialing"), !same(s, "announcing") { return s }
            sleep(until: Clock.monotonic() + 20_000_000)
        }
    }

    static func wait(_ ns: Namespace, _ line: String, _ wanted: String, _ name: StaticString) {
        let s = settled(ns, line)
        if !same(s, wanted) { print("namestest: \(line)\(s)") }
        check(same(s, wanted), name)
    }

    static func trimmed(_ text: String) -> String {
        String(decoding: text.utf8.prefix { $0 != 0x0A }, as: UTF8.self)
    }

    static func same(_ a: String?, _ b: String) -> Bool {
        guard let a else { return false }
        return a.utf8.elementsEqual(b.utf8)
    }

    static func starts(_ text: String, _ part: String) -> Bool { text.utf8.starts(with: part.utf8) }

    static func has(_ text: String, _ part: String) -> Bool {
        let a = Array(text.utf8), b = Array(part.utf8)
        var i = 0
        while i + b.count <= a.count {
            var k = 0
            while k < b.count, a[i + k] == b[k] { k += 1 }
            if k == b.count { return true }
            i += 1
        }
        return false
    }
}
