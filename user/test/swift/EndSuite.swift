// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sys

/// devmgr's end while its disks are written (kernel-athanor/tools/check-ends.sh,
/// which names the step on the command line as `sdtest.end=`): `fault` and
/// `exit` have the build of devmgr this image has do that, `kill` asks for
/// its end in every way there is, is refused, and has the machine rebooted;
/// `full` takes every Signal the kernel can make and has the machine rebooted by a session it had before;
/// each with writes to two NVMe disks under way, one raw and slow, one
/// through fs. `look` is the boot after one of them. The host judges the disks.
enum EndSuite {
    static var step: [UInt8]? {
        let key = Array("sdtest.end=".utf8)
        for w in Startup.current.environment where w.utf8.starts(with: key) { return Array(w.utf8.dropFirst(key.count)) }
        return nil
    }

    static func run(_ step: [UInt8]) {
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        check(SdSuite.wait { SdSuite.has(ns.readText("/svc/fs/status") ?? "", "check passed") }, "the volume opens and passes its check")
        print("sdtest: the volume passed its check")
        if step.elementsEqual("look".utf8) { return reboot(ns) }

        let raw = SdSuite.Asker("/dev/sdN0/scratch", writing: true)
        let files = Files()
        do throws(Status) {
            _ = try Thread.spawn { raw.run(ns) }
            _ = try Thread.spawn { files.run(ns) }
        } catch { return check(false, "a thread") }
        check(SdSuite.wait { raw.now.done > 0 && files.now > 2 } && !raw.now.over, "both disks are written")
        print("sdtest: two disks are being written")
        if step.elementsEqual("kill".utf8) {
            refused(ns)
            let was = raw.now.done
            check(SdSuite.wait { raw.now.done > was } && !raw.now.over, "the disks are written still")
            print("sdtest: devmgr can't be ended")
            return reboot(ns)
        }
        if step.elementsEqual("full".utf8) { return full(ns) }
        // No answer comes to this: it is asked on a thread of its own, or this one would wait with it.
        let asked = String(decoding: step, as: UTF8.self)
        do throws(Status) { _ = try Thread.spawn { _ = ns.writeText("/devmgr/ctl", asked) } } catch { return check(false, "a thread") }
        sleep(until: Clock.monotonic() + 20_000_000_000)
        check(false, "the machine runs on after devmgr's end")
    }

    /// Every Signal there is, held here, so that no program can make a session, or a thread it waits for. The boot has little enough
    /// memory that there are fewer of them than the handles this program may hold (check-ends.sh). (Not every Memory: a program whose heap
    /// has to grow ends without one.)
    static func full(_ ns: Namespace) {
        guard var ctl = try? ns.open("/svc/machine/ctl"), (try? ctl.stat(fields: 0)) != nil else { return check(false, "the machine's ctl") }
        var held = Held()
        let signals = held.fill { () throws(Status) in try Signal.create() }
        print("sdtest: \(signals.count) signals, then status \(signals.end.rawValue)")
        check(signals.end == .noMemory && signals.count > 0, "the kernel has no Signal left")
        print("sdtest: the kernel has no signal left")
        check((try? ctl.writeText("reboot")) != nil, "the machine is asked to reboot")
        sleep(until: Clock.monotonic() + 30_000_000_000)
        _ = consume held
        check(false, "the machine reboots")
    }

    struct Held: ~Copyable {
        var raw: [UInt64] = []
        /// Makes them until it is refused: how many, and why not one more.
        mutating func fill(_ make: () throws(Status) -> Handle) -> (count: Int, end: Status) {
            var count = 0
            while true {
                do throws(Status) { raw.append(try make().release()) } catch { return (count, error) }
                count += 1
            }
        }
    }

    static func refused(
_ ns: Namespace) {
        check(!ns.writeText("/svc/launcher/ctl", "kill devmgr"), "the launcher's kill")
        check(!ns.writeText("/svc/launcher/ctl", "restart devmgr"), "the launcher's restart")
        var found = 0
        for e in (try? ns.list("/proc")) ?? [] {
            guard NodeIPC.same(ns.readText("/proc/" + e.name + "/args") ?? "", "devmgr") else { continue }
            found += 1
            // Its driver hosts are of its note group, which is refused whole.
            let before = under(ns, e.name)
            check(!before.isEmpty, "devmgr's drivers are in /proc")
            for file in ["/note", "/ctl", "/notepg"] { check(!ns.writeText("/proc/" + e.name + file, "kill"), "/proc's kill") }
            let after = under(ns, e.name)
            check(before.elementsEqual(after, by: { NodeIPC.same($0, $1) }), "no driver was ended")
        }
        check(found == 1, "devmgr is in /proc")
    }

    /// The numbers of the programs right under `number`.
    static func under(_ ns: Namespace, _ number: String) -> [String] {
        var out: [String] = []
        for e in (try? ns.list("/proc")) ?? [] where NodeIPC.same(ns.readText("/proc/" + e.name + "/jobs") ?? "", number + " " + e.name + "\n") { out.append(e.name) }
        return out
    }

    static func reboot(_ ns: Namespace) {
        check(ns.writeText("/svc/machine/ctl", "reboot"), "the machine is asked to reboot")
        sleep(until: Clock.monotonic() + 30_000_000_000)
        check(false, "the machine reboots")
    }

    /// A file on the volume, written again and again and committed each time.
    final class Files: @unchecked Sendable {
        let lock = Lock()
        var rounds = 0
        var now: Int { lock.withLock { rounds } }

        func run(_ ns: Namespace) {
            guard var f = (try? ns.open("/data/written")) ?? (try? ns.create("/data/written", kind: .file)) else { return check(false, "a file on the volume") }
            let bytes = [UInt8](repeating: 0x57, count: NodeIPC.maxIO)
            while true {
                for k in 0..<32 { guard (try? f.write(offset: UInt64(k * bytes.count), bytes)) != nil else { return } }
                guard ns.writeText("/svc/fs/ctl", "sync") else { return }
                lock.withLock { rounds += 1 }
            }
        }
    }
}
