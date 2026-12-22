// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// A board's network, with nobody at its other end: its cards' statuses
/// and the address DHCP gives, printed; then the machine is asked to reboot. It opens
/// no connection. A machine without the card, or a cable, reboots too.
enum NetLease {
    /// How often it looks for the lease, 100 ms apart: 20 seconds in all.
    static var looks: Int { 200 }

    static func run() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        let cards = running(ns)
        if cards.isEmpty {
            print("nettest: no network card")
        } else {
            var given = ""
            var look = 0
            while look < looks, given.isEmpty {
                given = ns.readText("/net/ndb") ?? ""
                if given.isEmpty { sleep(until: Clock.monotonic() + 100_000_000) }
                look += 1
            }
            for card in cards { say(ns.readText(card) ?? "") }
            if given.isEmpty { print("nettest: no lease") } else { say(given) }
        }
        print("nettest: rebooting")
        do throws(NamespaceError) {
            var ctl = try ns.open("/svc/machine/ctl")
            check((try? ctl.writeText("reboot")) != nil, "the reboot asked for")
        } catch {
            print("nettest: /svc/machine/ctl: " + error.text)
            check(false, "the machine's ctl")
        }
    }

    /// The status files of the cards rge(3) runs, among devmgr's drivers: one in use starts with its chip.
    static func running(_ ns: Namespace) -> [String] {
        var out: [String] = []
        for e in (try? ns.list("/drivers")) ?? [] where e.name.utf8.starts(with: "rge-".utf8) {
            let path = "/drivers/" + e.name + "/status"
            if let status = ns.readText(path), status.utf8.starts(with: "chip ".utf8) { out.append(path) }
        }
        return out
    }

    static func say(_ text: String) {
        for line in text.utf8.split(separator: 0x0A) { print("nettest: " + String(decoding: line, as: UTF8.self)) }
    }
}
