// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// A driver that dies: devmgr starts it again with its device, and the
/// device answers under its old name. devmgr's tree is at /devmgr, and its
/// disks at /dev.
enum DeviceSuite {
    static func run() {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        rootRefused()
        named(ns)
        killed(ns)
        print("swift: device passed")
    }

    /// Only devmgr has the root lease.
    static func rootRefused() {
        var refused = false
        do throws(Status) { _ = try Lease.root() } catch { refused = true }
        check(refused, "another program is refused the root lease")
    }

    /// Every driver that was started answered before devmgr served.
    static func named(_ ns: Namespace) {
        let status = ns.readText("/devmgr/status") ?? ""
        check(has(status, " unanswered 0"), "every driver answered")
        check(has(status, " running dma passthrough"), "a driver runs")
        check(lists(ns, "/devmgr/dev", "sdF0"), "devmgr's dev lists the disk")
        check(lists(ns, "/dev", "sdF0"), "/dev lists the disk")
    }

    static func lists(_ ns: Namespace, _ path: String, _ name: String) -> Bool {
        do throws(NamespaceError) {
            for e in try ns.list(path) {
                if e.name.utf8.elementsEqual(name.utf8) { return true }
            }
        } catch { print("devicetest: " + path + ": " + error.text) }
        return false
    }

    static func killed(_ ns: Namespace) {
        let driver = disk(ns)
        check(!driver.isEmpty, "a disk's driver")
        let before = sector(ns)
        check(before.count == 512, "the disk's first sector")
        do throws(NamespaceError) {
            var ctl = try ns.open("/devmgr/hosts/ctl")
            check((try? ctl.writeText("kill " + driver)) != nil, "the driver killed")
        } catch {
            check(false, "the drivers' ctl")
        }
        while !has(ns.readText("/devmgr/hosts/status") ?? "", driver + " running restarts 1") {
            sleep(until: Clock.monotonic() + 20_000_000)
        }
        var after = sector(ns)
        while after.isEmpty {  // running, and not yet answering
            sleep(until: Clock.monotonic() + 20_000_000)
            after = sector(ns)
        }
        check(after.elementsEqual(before), "the disk reads the same from the new driver")
    }

    static func disk(_ ns: Namespace) -> String {
        for e in (try? ns.list("/devmgr/drivers")) ?? [] where e.name.utf8.starts(with: "virtio-blk-".utf8) { return e.name }
        return ""
    }

    static func sector(_ ns: Namespace) -> [UInt8] {
        guard var data = try? ns.open("/dev/sdF0/data"), let bytes = try? data.read(offset: 0, max: 512) else { return [] }
        return bytes
    }

    static func has(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        guard p.count <= t.count else { return false }
        for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
        return false
    }
}
