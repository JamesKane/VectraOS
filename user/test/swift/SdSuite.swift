// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Node
import Sd
import Sys

/// check-block.sh's disks: a virtio disk and the NVMe scratch disk, written
/// and read back by message and on a ring, and across their drivers'
/// restarts; an NVMe disk of another serial number, which the driver
/// refuses to write by every way there is to ask; and a slow virtio disk,
/// whose driver ends with requests in the device. Started without
/// `scratch`, the NVMe driver is the one every image has, which refuses the
/// scratch disk's writes too.
enum SdSuite {
    static func run() {
        var writes = false
        for a in Startup.current.args where NodeIPC.same(a, "scratch") { writes = true }
        guard let ns = Namespace.process else { return check(false, "the namespace") }
        let virtio = ready(ns, "virtio-blk", "unit sdF2\n"), nvme = ready(ns, "nvme", "unit sdN1\n")
        check(has(virtio, "interrupt MSI-X\n") && has(nvme, "interrupt MSI-X\n"), "the drivers' interrupts are the devices' messages")
        let scratch = unit(nvme, "serial athanor-scratch\n"), locked = unit(nvme, "serial locked\n")
        check(!scratch.isEmpty && !locked.isEmpty, "a disk for each serial number")
        written(ns, "/dev/sdF1", "test")
        if writes { written(ns, "/dev/" + scratch, "scratch") } else { refused(ns, "/dev/" + scratch, "scratch") }
        refused(ns, "/dev/" + locked, "test")
        restarted(ns, "/dev/sdF1/test", "virtio-blk")
        if writes { restarted(ns, "/dev/" + scratch + "/scratch", "nvme") }
        inFlight(ns, "/dev/sdF2/test", "virtio-blk")
        refused(ns, "/dev/" + locked, "test")
        check(has(ns.readText("/dev/nvme") ?? "", " failures 0\n"), "no request failed")
        print("swift: sd passed")
    }

    /// The driver's status, once it tells of `last`.
    static func ready(_ ns: Namespace, _ driver: String, _ last: String) -> String {
        var text = ""
        while !has(text, last) {
            text = ns.readText("/dev/" + driver) ?? ""
            if text.isEmpty { sleep(until: Clock.monotonic() + 20_000_000) }
        }
        return text
    }

    /// The unit whose lines in `status` hold `line`.
    static func unit(_ status: String, _ line: String) -> String {
        var name = ""
        for l in status.utf8.split(separator: 0x0A) {
            let text = String(decoding: l, as: UTF8.self)
            if text.utf8.starts(with: "unit ".utf8) { name = String(decoding: l.dropFirst(5), as: UTF8.self) }
            if NodeIPC.same(text + "\n", line) { return name }
        }
        return ""
    }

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
            check(ns.writeText("/svc/launcher/ctl", "kill " + driver), "the driver is ended")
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
        let started = (try? Thread.spawn { message.run() }.release()) != nil && (try? Thread.spawn { ring.run() }.release()) != nil
        guard started else { return check(false, "the writers' threads") }
        message.wait(2)
        ring.wait(2)
        check(ns.writeText("/svc/launcher/ctl", "kill " + driver), "the driver is ended")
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

    static func has(_ text: String, _ part: String) -> Bool {
        let t = Array(text.utf8), p = Array(part.utf8)
        guard t.count >= p.count else { return false }
        for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
        return false
    }
}
