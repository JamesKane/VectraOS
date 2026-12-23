// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// The address DHCP gave, a TCP connection out and one in, with check-net.sh
/// at their other ends: `count` numbered lines each way, compared whole, and
/// each side reads the end the other sent. Between them, ARP asked and
/// answered in a conversation of its own with the card.
enum NetSuite {
    static var count: Int { 20_000 }
    static var out: String { "tcp!10.0.2.100!7000" }
    static var port: String { "7001" }

    static func run() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        lease(ns)
        do throws(DialError) {
            dialed(ns, try ns.dial(out))
            resolved(ns)
            frames(ns)
            let announced = try ns.announce("tcp!*!\(port)")
            print("nettest: listening on \(port)")
            let call = try ns.listen(announced)
            answered(ns, try ns.accept(call))
            _ = consume announced
        } catch {
            print("nettest: \(error.reason)")
            check(false, "a connection")
        }
        print("swift: net passed")
    }

    /// Waits for the lease: `ndb` is empty until there is one.
    /// (QEMU's restricted network offers no gateway or name server.)
    static func lease(_ ns: Namespace) {
        var given = ""
        while given.isEmpty {
            given = ns.readText("/net/ndb") ?? ""
            if given.isEmpty { sleep(until: Clock.monotonic() + 20_000_000) }
        }
        check(has(given, "ip=10.0.2.15 ipmask=255.255.255.0"), "the lease's address and mask")
        check(has(ns.readText("/net/ipselftab") ?? "", "10.0.2.15"), "the address is ours")
        check(has(ns.readText("/net/ipifc/0/status") ?? "", "device /net/ether0 "), "the interface is the card's")
    }

    /// The address dialed was found by ARP.
    static func resolved(_ ns: Namespace) {
        let table = ns.readText("/net/arp") ?? ""
        var found = false
        for line in table.utf8.split(separator: 0x0A) {
            let text = String(decoding: line, as: UTF8.self)
            if has(text, "10.0.2.100"), has(text, "OK") { found = true }
        }
        check(found, "an ARP entry for the address dialed")
    }

    /// The card itself (ether(3)), beside the stack that uses it: a
    /// conversation of our own for one type of frame, in which we ask by ARP
    /// for the address dialed and read the reply.
    static func frames(_ ns: Namespace) {
        var mac: [UInt8] = []
        var high: UInt8? = nil
        for c in (ns.readText("/card/ether0/addr") ?? "").utf8 {
            guard c >= 0x30 && c <= 0x39 || c >= 0x61 && c <= 0x66 else { break }
            let digit = c <= 0x39 ? c - 0x30 : c - 0x61 + 10
            if let h = high { mac.append(h << 4 | digit); high = nil } else { high = digit }
        }
        check(mac.count == 6, "the card's address")
        guard var ctl = try? ns.open("/card/ether0/clone"), let said = try? ctl.readAll() else { return check(false, "a conversation with the card") }
        var number = ""
        for b in said where b != 0x20 { number += String(b - 0x30) }
        check((try? ctl.writeText("connect 0x806")) != nil, "it takes ARP's frames")
        guard var data = try? ns.open("/card/ether0/" + number + "/data") else { return check(false, "its data") }
        let asked: [UInt8] = [10, 0, 2, 100]
        var request = [UInt8](repeating: 0xFF, count: 6)
        request += mac
        request += [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
        request += mac
        request += [10, 0, 2, 15, 0, 0, 0, 0, 0, 0]
        request += asked
        request += [UInt8](repeating: 0, count: 60 - request.count)
        check((try? data.write(offset: 0, request)) == 60, "a frame is sent")
        // Others' ARP may come first; the run's limit bounds the wait.
        while true {
            guard let f = try? data.read(offset: 0, max: 2048), !f.isEmpty else { return check(false, "a frame is read") }
            if f.count >= 42, f[20] == 0, f[21] == 2, f[28..<32].elementsEqual(asked), f[32..<38].elementsEqual(mac) { break }
        }
        let stats = ns.readText("/card/ether0/stats") ?? ""
        check(has(stats, "link: 1\n") && !has(stats, "\nout: 0\n"), "its stats: the link up, and frames sent")
        _ = consume data
        _ = consume ctl
    }

    /// The connection out: both directions at once, then our end, which the
    /// listener answers with its own.
    static func dialed(_ ns: Namespace, _ connection: consuming NetConnection) {
        var c = connection
        let mine = lines("guest out"), theirs = lines("host out")
        var got: [UInt8] = [], sent = 0
        while sent < mine.count || got.count < theirs.count {
            if sent < mine.count { sent += write(ns, &c, mine, from: sent) }
            if got.count < theirs.count {
                let part = read(&c)
                if part.isEmpty { return check(false, "the listener ended early") }
                got += part
            }
        }
        check(got == theirs, "the listener's lines, whole")
        end(ns, &c)
        check(read(&c).isEmpty, "the listener's end")
        finished(ns, c.dir)
        _ = consume c
    }

    /// The connection in: the caller's lines to its end, then ours.
    static func answered(_ ns: Namespace, _ connection: consuming NetConnection) {
        var c = connection
        var got: [UInt8] = [], part = read(&c)
        while !part.isEmpty {
            got += part
            part = read(&c)
        }
        check(got == lines("host in"), "the caller's lines, whole, and its end")
        let mine = lines("guest in")
        var sent = 0
        while sent < mine.count { sent += write(ns, &c, mine, from: sent) }
        end(ns, &c)
        finished(ns, c.dir)
        _ = consume c
    }

    static func lines(_ who: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for i in 0..<count {
            bytes.append(contentsOf: who.utf8)
            bytes.append(0x20)
            bytes.append(contentsOf: String(i).utf8)
            bytes.append(0x0A)
        }
        return bytes
    }

    /// Up to 8 KiB of `bytes`; how many went.
    static func write(_ ns: Namespace, _ c: inout NetConnection, _ bytes: [UInt8], from at: Int) -> Int {
        if let n = try? c.data.write(offset: 0, Array(bytes[at..<min(at + 8192, bytes.count)])), n > 0 { return Int(n) }
        print("nettest: \(at) bytes sent, then \(ns.readText(c.dir + "/status") ?? "no status")")
        check(false, "a write")
        return 0
    }

    /// What has come, waiting for some; empty at the peer's end.
    static func read(_ c: inout NetConnection) -> [UInt8] {
        guard let part = try? c.data.read(offset: 0, max: 8192) else { check(false, "a read"); return [] }
        return part
    }

    /// The end of what we send; reads go on.
    static func end(_ ns: Namespace, _ c: inout NetConnection) {
        if (try? c.ctl.writeText("close")) != nil { return }
        print("nettest: at the end, \(ns.readText(c.dir + "/status") ?? "no status")")
        check(false, "the end sent")
    }

    /// Waits until the peer has acknowledged our end too: both have been seen.
    static func finished(_ ns: Namespace, _ dir: String) {
        while true {
            let status = ns.readText(dir + "/status") ?? ""
            if has(status, "Time_wait") || has(status, "Closed") { return }
            check(has(status, "Finwait") || has(status, "Closing") || has(status, "Last_ack"), "a connection that is ending")
            sleep(until: Clock.monotonic() + 10_000_000)
        }
    }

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
