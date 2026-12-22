// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// A board's network, with nobody at its other end: the card's status and the
/// address DHCP gives, printed; then the launcher is asked to reboot. It opens
/// no connection. A machine without the card, or a cable, reboots too.
enum NetLease {
    /// How often it looks for the lease, 100 ms apart: 20 seconds in all.
    static var looks: Int { 200 }

    static func run() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        let card = ns.readText("/card/status") ?? ""
        // The status of a card in use starts with its chip.
        if card.utf8.starts(with: "chip ".utf8) {
            var given = ""
            var look = 0
            while look < looks, given.isEmpty {
                given = ns.readText("/net/ndb") ?? ""
                if given.isEmpty { sleep(until: Clock.monotonic() + 100_000_000) }
                look += 1
            }
            say(ns.readText("/card/status") ?? "")
            if given.isEmpty { print("nettest: no lease") } else { say(given) }
        } else {
            say(card)
        }
        print("nettest: rebooting")
        do throws(NamespaceError) {
            var ctl = try ns.open("/svc/launcher/ctl")
            check((try? ctl.writeText("reboot")) != nil, "the reboot asked for")
        } catch {
            check(false, "the launcher's ctl")
        }
    }

    static func say(_ text: String) {
        for line in text.utf8.split(separator: 0x0A) { print("nettest: " + String(decoding: line, as: UTF8.self)) }
    }
}
