// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sd
import Sys

/// check-block.sh's disks: a virtio disk and the NVMe scratch disk, written
/// and read back by message and on a ring, and across their drivers'
/// restarts; an NVMe disk of another serial number, which the driver
/// refuses to write by every way there is to ask; and a slow virtio disk,
/// whose driver ends with requests in the device. Of that one and of a slow
/// NVMe disk the memory is watched too: what a driver leaves when it ends
/// with requests in its device is nobody else's until they are over. Started
/// without `scratch`, the NVMe driver is the one every image has, which refuses the
/// scratch disk's writes too.
enum SdSuite {
    static func run() {
        var writes = false
        for a in Startup.current.args where NodeIPC.same(a, "scratch") { writes = true }
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        // A disk's number is its driver's place among those of its kind, by the bus's order.
        let virtio = services(ns, "virtio-blk-"), nvme = services(ns, "nvme-")
        guard virtio.count == 3, nvme.count == 3 else { return check(false, "a driver a disk") }
        for s in virtio + nvme { check(has(status(ns, s), "interrupt MSI-X\n"), "the drivers' interrupts are the devices' messages") }
        check(has(status(ns, nvme[0]), "serial athanor-scratch\n") && has(status(ns, nvme[1]), "serial locked\n"), "a disk for each serial number")
        let scratch = "sdN0", locked = "sdN1"
        written(ns, "/dev/sdF1", "test")
        if writes { written(ns, "/dev/" + scratch, "scratch") } else { refused(ns, "/dev/" + scratch, "scratch") }
        refused(ns, "/dev/" + locked, "test")
        restarted(ns, "/dev/sdF1/test", virtio[1])
        if writes { restarted(ns, "/dev/" + scratch + "/scratch", nvme[0]) }
        // Over the disk that is slow, which `scratch`'s boot has no need of.
        if !writes { inFlight(ns, "/dev/sdF2/test", virtio[2]) }
        // devmgr resets NVMe's devices, whose memory it lets go at once; virtio's only their next driver can reset.
        abandoned(ns, "/dev/sdN2/" + (writes ? "scratch" : "test"), nvme[2], writing: writes, resets: true)
        if !writes {
            abandoned(ns, "/dev/sdF2/other", virtio[2], writing: false, resets: false)
            abandoned(ns, "/dev/sdF2/other", virtio[2], writing: true, resets: false)
        }
        refused(ns, "/dev/" + locked, "test")
        for s in virtio + nvme { check(has(status(ns, s), " failures 0\n"), "no request failed") }
        print("swift: sd passed")
    }

    /// devmgr's hosts of the driver whose services' names start with `prefix`, in the bus's order.
    static func services(_ ns: Namespace, _ prefix: String) -> [String] {
        var out: [String] = []
        for e in (try? ns.list("/devmgr/drivers")) ?? [] where e.name.utf8.starts(with: prefix.utf8) { out.append(e.name) }
        out.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        return out
    }

    static func status(_ ns: Namespace, _ service: String) -> String { ns.readText("/devmgr/drivers/" + service + "/status") ?? "" }

    static func pattern(_ count: Int, _ seed: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for i in 0..<count { out.append(UInt8(truncatingIfNeeded: i &* 7 &+ i >> 9 &+ seed)) }
        return out
    }

    static func open(_ ns: Namespace, _ path: String) -> SdFile {
        do throws(NamespaceError) { return try SdFile(path, in: ns) } catch { Process.fail("sdtest: can't open \(path)") }
    }

    /// A partition of a disk that may be written.
    static func written(_ ns: Namespace, _ disk: String, _ name: String) {
        guard let control = SdControl.read(disk, in: ns) else { return check(false, "a disk's ctl") }
        check(!control.readOnly && control.sectorSize == 512, "the disk says it may be written")
        let file = open(ns, disk + "/" + name)
        check(control.partitions.count == 2 && file.partition.start > 0 && file.size > 4 << 20, "the partition")
        let short = pattern(8192, 1), long = pattern(1 << 20, 2)
        do throws(NodeIPC.NodeError) {
            try file.write(at: 512, short)
            check(try file.read(at: 512, count: 8192) == short, "what a message wrote")
            try file.write(at: 1 << 20, long)
            check(try file.read(at: 1 << 20, count: 1 << 20) == long, "what a ring wrote")
            check(try file.read(at: 1 << 20 + 100, count: 5000) == Array(long[100..<5100]), "a read from the middle of a sector")
            try file.flush()
        } catch { check(false, "a request to a disk that may be written") }
        // The same bytes through the whole disk's file.
        let whole = open(ns, disk + "/data")
        check((try? whole.read(at: file.partition.start * 512 + 512, count: 8192)) == short, "the partition's place on the disk")
        check(file.reopened == 0 && whole.reopened == 0, "one driver all the way")
    }

    /// A read-only disk refuses a write by message, on a ring, to a
    /// partition and to the whole disk, and holds what it held.
    static func refused(_ ns: Namespace, _ disk: String, _ name: String) {
        guard let control = SdControl.read(disk, in: ns) else { return check(false, "a read-only disk's ctl") }
        check(control.readOnly, "the disk says it is read-only")
        for file in [name, "data"] {
            let path = disk + "/" + file
            let held = open(ns, path)
            let before = (try? held.read(at: 0, count: 65536)) ?? []
            check(before.count == 65536, "a read-only disk is read")
            check(denied { () throws(NodeIPC.NodeError) in try held.write(at: 0, pattern(512, 3)) }, "the client refuses a write")
            // The driver itself, asked past that client.
            guard var data = try? ns.open(path) else { return check(false, "a read-only disk's file") }
            check(refuses { () throws(NodeIPC.NodeClient.Failure) in _ = try data.write(offset: 0, pattern(512, 3)) }, "a write by message is refused")
            guard var ring = try? NodeBulkChannel(attachingTo: &data, slots: 4, dataSize: 65536) else { return check(false, "a read-only disk's ring") }
            check(refuses { () throws(NodeIPC.NodeClient.Failure) in _ = try ring.write(at: 0, pattern(4096, 3)) }, "a write on a ring is refused")
            check((try? held.read(at: 0, count: 65536)) == before, "the disk holds what it held")
        }
        print("sdtest: \(disk) refused every write")
    }

    static func denied(_ body: () throws(NodeIPC.NodeError) -> Void) -> Bool {
        do throws(NodeIPC.NodeError) { try body() } catch { return error == .denied }
        return false
    }

    static func refuses(_ body: () throws(NodeIPC.NodeClient.Failure) -> Void) -> Bool {
        do throws(NodeIPC.NodeClient.Failure) { try body() } catch {
            if case .remote(.denied) = error { return true }
        }
        return false
    }

    /// The driver ends while the file is held, on a ring and with none: what
    /// was written is read, and more is written, on the one that follows.
    static func restarted(_ ns: Namespace, _ path: String, _ driver: String) {
        let ringed = open(ns, path), plain = open(ns, path)
        let long = pattern(1 << 20, 4), short = pattern(4096, 5)
        do throws(NodeIPC.NodeError) {
            try ringed.write(at: 2 << 20, long)
            check(try plain.read(at: 2 << 20, count: 4096) == Array(long[0..<4096]), "two files on one partition")
            check(ns.writeText("/devmgr/hosts/ctl", "kill " + driver), "the driver is ended")
            check(try ringed.read(at: 2 << 20, count: 1 << 20) == long, "what was written before the restart")
            try plain.write(at: 0, short)
            check(try ringed.read(at: 0, count: 4096) == short, "what was written after it")
            try plain.flush()
        } catch { check(false, "a request across the driver's restart") }
        check(ringed.reopened == 1 && plain.reopened == 1, "each file was opened again once")
        print("sdtest: \(path) came back after its driver restarted")
    }

    /// A file written over and over on a thread of its own, until told to stop.
    final class Writer: @unchecked Sendable {
        let file: SdFile
        let count: Int
        let lock = Lock()
        var state = (done: 0, failed: false, stop: false, over: false)

        init(_ file: SdFile, _ count: Int) { self.file = file; self.count = count }

        var now: (done: Int, failed: Bool, stop: Bool, over: Bool) { lock.withLock { state } }

        func run() {
            while !now.stop {
                do throws(NodeIPC.NodeError) { try file.write(at: 0, pattern(count, now.done)) } catch {
                    lock.withLock { state.failed = true }
                    break
                }
                lock.withLock { state.done += 1 }
            }
            lock.withLock { state.over = true }
        }

        /// Waits for `n` writes done, or its end.
        func wait(_ n: Int) { while now.done < n && !now.over { sleep(until: Clock.monotonic() + 10_000_000) } }

        func end() {
            lock.withLock { state.stop = true }
            while !now.over { sleep(until: Clock.monotonic() + 10_000_000) }
        }
    }

    /// The driver ends with a write by message and one on a ring in the
    /// device, which takes longer over each than the kill does: the call's
    /// caller is told `canceled` (it had been taken) and the ring's wait
    /// `revoked`, and both are asked again of the next driver.
    static func inFlight(_ ns: Namespace, _ path: String, _ driver: String) {
        guard let control = SdControl.read("/dev/sdF2", in: ns) else { return check(false, "the slow disk's ctl") }
        check(!control.readOnly, "the slow disk may be written")
        let message = Writer(open(ns, path), 4096), ring = Writer(open(ns, "/dev/sdF2/other"), 65536)
        do throws(Status) {
            _ = try Thread.spawn { message.run() }
            _ = try Thread.spawn { ring.run() }
        } catch { return check(false, "the writers' threads") }
        message.wait(2)
        ring.wait(2)
        check(ns.writeText("/devmgr/hosts/ctl", "kill " + driver), "the driver is ended")
        let before = (message.now.done, ring.now.done)
        message.wait(before.0 + 2)
        ring.wait(before.1 + 2)
        message.end()
        ring.end()
        for w in [message, ring] {
            check(!w.now.failed && w.file.reopened == 1, "a writer went on over the restart")
            check((try? w.file.read(at: 0, count: w.count)) == pattern(w.count, w.now.done - 1), "the last write answered")
        }
        check(message.file.lost == .canceled, "a call taken is canceled")
        check(ring.file.lost == .revoked, "a ring's wait is revoked")
        print("sdtest: \(path): its driver ended with a call taken and a ring waited on, and both were answered by the next")
    }

    /// Asks a disk for the same 256 KiB again and again, on a ring of its own
    /// that isn't opened again when its driver goes, until it does.
    final class Asker: @unchecked Sendable {
        let path: String, writing: Bool
        let lock = Lock()
        var state = (done: 0, over: false)
        static let bytes = 256 << 10
        init(_ path: String, writing: Bool) { self.path = path; self.writing = writing }

        var now: (done: Int, over: Bool) { lock.withLock { state } }

        func run(_ ns: Namespace) {
            defer { lock.withLock { state.over = true } }
            guard var data = try? ns.open(path), var ring = try? NodeBulkChannel(attachingTo: &data, slots: 4, dataSize: Self.bytes) else { return }
            let own = [UInt8](repeating: 0x57, count: Self.bytes)
            while true {
                do throws(NodeIPC.NodeClient.Failure) {
                    if writing { _ = try ring.write(at: 0, own) } else { _ = try ring.read(at: 0, count: Self.bytes) }
                } catch { return }
                lock.withLock { state.done += 1 }
            }
        }
    }

    /// The canary's (canary(3)) count of `word`.
    static func canary(_ ns: Namespace, _ word: String) -> Int {
        guard let service = services(ns, "canary-").first else { return -1 }
        let file = NodeIPC.same(word, "spoiled") ? "/spoiled" : "/status"
        for line in (ns.readText("/devmgr/drivers/" + service + file) ?? "").split(separator: "\n") {
            let words = line.split(separator: " ")
            if words.count == 2, NodeIPC.same(String(words[0]), word) { return Int(words[1]) ?? -1 }
        }
        return -1
    }

    static func canary(_ ns: Namespace, tell command: String) {
        guard let service = services(ns, "canary-").first else { return check(false, "the canary's driver") }
        check(ns.writeText("/devmgr/drivers/" + service + "/ctl", command), "the canary is told")
    }

    /// Waits for `what`, 20 s at most.
    static func wait(_ what: () -> Bool) -> Bool {
        let end = Clock.monotonic() + 20_000_000_000
        while !what() {
            guard Clock.monotonic() < end else { return false }
            sleep(until: Clock.monotonic() + 10_000_000)
        }
        return true
    }

    static func line(_ ns: Namespace, _ driver: String) -> String {
        for l in (ns.readText("/devmgr/hosts/status") ?? "").split(separator: "\n") where l.utf8.starts(with: (driver + " ").utf8) { return String(l) }
        return ""
    }

    /// The driver ends with four transfers of 64 KiB in its device, whose memory
    /// is wanted at once: the canary has all the rest of the pool, and takes what
    /// comes free the moment it does. One that devmgr `resets` gives it up at
    /// once, another only when a driver that works has it. No word of the canary's
    /// is written by a transfer that comes late, nor is any on the disk.
    static func abandoned(_ ns: Namespace, _ path: String, _ driver: String, writing: Bool, resets: Bool) {
        canary(ns, tell: "take")
        let asker = Asker(path, writing: writing)
        do throws(Status) { _ = try Thread.spawn { asker.run(ns) } } catch { return check(false, "a thread") }
        check(wait { asker.now.done > 0 || asker.now.over } && !asker.now.over, "the slow disk answers")
        canary(ns, tell: "grab")
        let was = line(ns, driver)
        check(ns.writeText("/devmgr/hosts/ctl", "kill " + driver), "the driver is ended")
        check(wait { asker.now.over && !NodeIPC.same(line(ns, driver), was) }, "it ended with transfers under way")
        if resets {
            check(wait { canary(ns, "grabbed") >= Asker.bytes }, "the memory it left is another's")
        } else {
            // The next driver finds no memory and says so: that is no word that its device is quiet.
            check(wait { has(status(ns, driver), "FAILED") }, "the next driver has no memory")
            check(canary(ns, "grabbed") == 0, "a device that can't be reset keeps its memory")
        }
        canary(ns, tell: "leave")
        // The next driver found no memory, and serves no disk: another is started.
        check(ns.writeText("/devmgr/hosts/ctl", "restart " + driver), "the driver is started again")
        var opened: SdFile?
        check(wait { opened = try? SdFile(path, in: ns, patience: 1_000_000_000); return opened != nil }, "the next driver answers")
        guard let next = opened, let bytes = try? next.read(at: 0, count: Asker.bytes) else { return check(false, "the next driver reads") }
        // All that is free now, what the driver left with it.
        canary(ns, tell: "take")
        check(canary(ns, "held") > Asker.bytes && canary(ns, "spoiled") == 0, "memory given back is written by no device")
        if writing {
            var foreign = 0
            for b in bytes where b != 0x57 && b != 0 { foreign += 1 }
            check(foreign == 0, "the disk has what its writer wrote and nothing else")
        }
        canary(ns, tell: "drop")
        print("sdtest: \(path): its driver ended with " + (writing ? "writes" : "reads") + " in the device, and no other's memory was " + (writing ? "read" : "written"))
    }

    static func has(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        guard t.count >= p.count else { return false }
        for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
        return false
    }
}
