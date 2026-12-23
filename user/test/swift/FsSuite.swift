// SPDX-License-Identifier: BSD-3-Clause

import Fs
import IPC
import Node
import Sys

/// Files mapped from the fs service (its `map`), whose pages it brings in as
/// they are touched. It runs in two boots of one disk: the first makes the
/// files and reads them while fs has their pages, the second reads them cold,
/// so that each page comes by this program's own fault. And its queries: an
/// index made in the first boot is there in the second. fs's own word on it
/// (its `status`) says when it has committed, and what it keeps in memory.
enum FsSuite {
    static let size = 3 << 20
    static let small = 1 << 20

    static func run() {
        guard let ns = try? Namespace(Startup.current), let to = try? ns.connect("/data"),
            var data = try? FsIPC.DirectoryClient(connect: to)
        else { return check(false, "/data is there") }
        if let made = try? data.directory("fstest") {
            var dir = made
            cold(&dir)
            cut(&dir)
            letGo(ns, &dir)
            removed(&dir)
            kept(&data)
            print("swift: files cold passed")
        } else {
            guard var dir = try? data.makeDirectory("fstest") else { return check(false, "a directory is made") }
            warm(&dir)
            committed(ns, &data)
            queries(&data)
            print("swift: files warm passed")
        }
        Process.exit(code: 0)
    }

    /// The byte at `i` of a file of `seed`'s: no page is another's.
    static func byte(_ i: Int, _ seed: Int) -> UInt8 { UInt8(truncatingIfNeeded: i &* 31 &+ (i >> 12) &* 7 &+ seed) }

    static func pattern(_ count: Int, _ seed: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        for i in 0..<count { out.append(byte(i, seed)) }
        return out
    }

    /// Whether `got` is `count` bytes of the file of `seed`'s from `at`.
    static func holds(_ got: [UInt8]?, at: Int, count: Int, _ seed: Int) -> Bool {
        guard let got, got.count == count else { return false }
        for i in 0..<count where got[i] != byte(at + i, seed) { return false }
        return true
    }

    static func zeros(_ got: [UInt8]?, count: Int) -> Bool {
        guard let got, got.count == count else { return false }
        for b in got where b != 0 { return false }
        return true
    }

    static func warm(_ dir: inout FsIPC.DirectoryClient) {
        guard var big = try? dir.makeFile("big"), var other = try? dir.makeFile("cut") else {
            return check(false, "two files are made")
        }
        check((try? big.write(pattern(size, 1))) != nil, "3 MiB are written")
        check((try? other.write(pattern(small, 2))) != nil, "1 MiB is written")
        guard let map = try? big.mapped() else { return check(false, "a file is mapped") }
        check(map.size == UInt64(size), "the mapping says the file's size")
        check(holds(map.read(offset: 0, count: size), at: 0, count: size, 1), "the mapping holds what was written")
        // A write shows in a mapping already made, and is undone again.
        check((try? big.write([1, 2, 3], at: 8190)) != nil, "a write over two pages")
        check(map.read(offset: 8190, count: 3) == [1, 2, 3], "a mapping shows a write made after it")
        var back: [UInt8] = []
        for i in 8190..<8193 { back.append(byte(i, 1)) }
        check((try? big.write(back, at: 8190)) != nil, "the bytes written back")
        check((try? big.sync()) != nil && (try? other.sync()) != nil, "both are synced")
        // For the second boot, which removes it before it has read any of it.
        guard var unread = try? dir.makeFile("unread") else { return check(false, "another file is made") }
        check((try? unread.write(pattern(300_000, 4))) != nil && (try? unread.sync()) != nil, "it is written and synced")
        _ = consume unread

        // Removed while it is mapped: the mapping says so, and its pages stay.
        guard var gone = try? dir.makeFile("gone") else { return check(false, "a third file is made") }
        check((try? gone.write(pattern(100_000, 3))) != nil, "it is written")
        guard let last = try? gone.mapped() else { return check(false, "it is mapped") }
        guard let again = try? dir.walk(to: "gone") else { return check(false, "it is walked to") }
        var node = NodeIPC.NodeClient(channel: again)
        check((try? node.remove()) != nil, "it is removed")
        check(!last.isCurrent && last.read(offset: 0, count: 10) == nil, "the mapping of a removed file is not read")
        check(holds(try? gone.readAll(), at: 0, count: 100_000, 3), "a removed file is read while it is open")
        _ = consume node
        _ = consume big
        _ = consume other
        _ = consume gone
    }

    /// The number after `word` on the line of fs's status that starts with it.
    static func says(_ ns: Namespace, _ word: String) -> Int {
        for line in (ns.readText("/svc/fs/status") ?? "").utf8.split(separator: 0x0A) {
            let words = line.split(separator: 0x20)
            if words.count > 1, words[0].elementsEqual(word.utf8) { return Int(String(decoding: Array(words[1]), as: UTF8.self)) ?? -1 }
        }
        return -1
    }

    /// What is written is on the disk without being asked for: fs commits by itself. (The run's limit bounds the wait.)
    static func committed(_ ns: Namespace, _ data: inout FsIPC.DirectoryClient) {
        check((try? data.sync()) != nil, "all so far is synced")
        let before = says(ns, "commits")
        guard var file = try? data.makeFile("left"), (try? file.write(pattern(5000, 5))) != nil else { return check(false, "a file is written and left") }
        check(before >= 0, "status counts the commits")
        while says(ns, "commits") <= before { sleep(until: Clock.monotonic() + 50_000_000) }
        _ = consume file
    }

    static let year = "Test:Year"

    static func found(_ data: inout FsIPC.DirectoryClient) -> [String] {
        var out: [String] = []
        for m in (try? data.query("Test:Year > 1990", scan: false)) ?? [] { out.append(m.path) }
        return out
    }

    static func indexed(_ data: inout FsIPC.DirectoryClient) -> Bool {
        for i in (try? data.indices()) ?? [] where i.name.utf8.elementsEqual(year.utf8) && !i.building { return true }
        return false
    }

    /// An index declared, a query through it, a live query that hears a file come to match, and a directory's whole listing in one memory.
    static func queries(_ data: inout FsIPC.DirectoryClient) {
        check((try? data.query("Test:Year > 1990", scan: false)) == nil, "a query without an index is refused")
        check((try? data.declareIndex(year, kind: 2, caseless: false)) != nil && indexed(&data), "an index is declared, and filled")
        guard var first = try? data.makeFile("q1"), (try? first.setAttribute(.int64(year, 1993))) != nil else { return check(false, "a file with an attribute") }
        let one = found(&data)
        check(one.count == 1 && one[0].utf8.elementsEqual("/q1".utf8), "a query finds it through the index")
        guard let to = try? data.live("Test:Year > 1990", scan: false), var live = try? FsIPC.LiveQueryClient(connect: to) else { return check(false, "a live query") }
        func next() -> FsIPC.QueryChange? {
            guard case .changed(let c)? = try? live.nextEvent(deadline: infiniteDeadline) else { return nil }  // the run's limit bounds it
            return c
        }
        let now = next()
        check(now?.path.utf8.elementsEqual("/q1".utf8) == true, "it says what matches now")
        var current = false
        if case .current? = next()?.kind { current = true }
        check(current, "and that this was all")
        guard var second = try? data.makeFile("q2"), (try? second.setAttribute(.int64(year, 2001))) != nil else { return check(false, "a second file with one") }
        let came = next()
        var added = false
        if case .added? = came?.kind { added = true }
        check(added && came?.path.utf8.elementsEqual("/q2".utf8) == true, "and a file as it comes to match")

        let batched = (try? data.listAll(attributes: [year])) ?? []
        var whole = -1
        if let memory = try? data.wholeListing(attributes: [year]), let info = try? Memory.info(memory),
            let map = try? Mapping(shared: memory, length: info.pages * 4096, writable: false)
        {
            let bytes = unsafe Array(UnsafeRawBufferPointer(start: map.address, count: Int(info.pages) * 4096))
            whole = ListingVMO.Reader(bytes)?.count ?? -1
        }
        check(batched.count >= 3 && whole == batched.count, "the whole listing is the batched one")
        check((try? data.sync()) != nil, "all of it is synced")
        _ = consume first
        _ = consume second
        _ = consume live
    }

    /// The next boot has the index, and it finds the files.
    static func kept(_ data: inout FsIPC.DirectoryClient) {
        check(indexed(&data), "the index is there after a reboot")
        check(found(&data).count == 2, "and finds both files")
    }

    static func cold(_ dir: inout FsIPC.DirectoryClient) {
        guard var big = try? dir.file("big"), let map = try? big.mapped() else { return check(false, "the file is mapped cold") }
        check(map.size == UInt64(size), "a cold mapping says the file's size")
        // From the end back, a page in each 37, then the whole.
        var at = size - 100
        while at >= 0 {
            check(holds(map.read(offset: UInt64(at), count: 100), at: at, count: 100, 1), "a page is brought in as it is touched")
            at -= 37 * 4096
        }
        check(holds(map.read(offset: 0, count: size), at: 0, count: size, 1), "the whole file, cold")
        check(holds(try? big.readAll(), at: 0, count: size, 1), "and by reads")
        _ = consume big
    }

    /// A file cut and grown again while it is mapped and mostly not in memory: what was past the cut is zeros, never what it held.
    static func cut(_ dir: inout FsIPC.DirectoryClient) {
        guard var file = try? dir.file("cut"), let map = try? file.mapped() else { return check(false, "the second file is mapped cold") }
        check(holds(map.read(offset: 0, count: 64), at: 0, count: 64, 2), "its first page")
        check((try? file.resize(5000)) != nil, "it is cut")
        check(map.size == 5000 && holds(map.read(offset: 0, count: 8192), at: 0, count: 5000, 2), "a cut file ends where it was cut")
        check((try? file.resize(UInt64(small))) != nil, "it is grown again")
        guard let now = try? file.mapped() else { return check(false, "it is mapped again") }
        check(holds(now.read(offset: 0, count: 5000), at: 0, count: 5000, 2), "what was before the cut is there")
        check(zeros(now.read(offset: 5000, count: small - 5000), count: small - 5000), "what was past it is zeros")
        check(zeros(map.read(offset: 5000, count: small - 5000), count: small - 5000), "in the first mapping too")
        check((try? file.write(pattern(4096, 2), at: 0)) != nil && (try? file.sync()) != nil, "it is written and synced")
        check(holds(map.read(offset: 0, count: 4096), at: 0, count: 4096, 2), "and read")
        _ = consume file
    }

    /// Removed while it is mapped and before any of it was read: its
    /// pages still come from the disk as they are touched,
    /// for as long as the file is open.
    static func removed(_ dir: inout FsIPC.DirectoryClient) {
        guard var file = try? dir.file("unread"), let map = try? file.map(), let mapping = try? Mapping(map.data, length: 300_000, writable: false),
            let again = try? dir.walk(to: "unread")
        else { return check(false, "a third file is mapped cold") }
        var node = NodeIPC.NodeClient(channel: again)
        check((try? node.remove()) != nil, "it is removed")
        check((try? dir.file("unread")) == nil, "its name is gone")
        var whole = true
        for i in 0..<300_000 where mapping.load(UInt8.self, at: i) != byte(i, 4) { whole = false; break }
        check(whole, "a removed file's mapping still reads, from the disk")
        _ = consume node
        _ = consume file
    }

    /// The kernel takes no page of a mapped file back, so what fs lets go,
    /// once its files hold more than their share of the machine's memory, is
    /// whole files that nobody maps, the least used first. `big` was mapped
    /// and read, and is not mapped now: files of holes are mapped and read
    /// until fs keeps fewer files, and it is read again from the disk.
    static func letGo(_ ns: Namespace, _ dir: inout FsIPC.DirectoryClient) {
        let hole = 32 << 20
        var fillers: [Filler] = []
        var gone = false
        // (check-files.sh gives the machine 2 GiB, whose share is 256 MiB: eight of them.)
        while !gone, fillers.count < 12 {
            let before = says(ns, "files")
            guard var file = try? dir.makeFile("hole\(fillers.count)"), (try? file.resize(UInt64(hole))) != nil, let map = try? file.mapped() else {
                return check(false, "a file of holes is mapped")
            }
            // A page in each sixteen: fs brings no fewer at once.
            var at = 0
            while at < hole {
                check(map.read(offset: UInt64(at), count: 1) == [0], "a hole reads as zeros")
                at += 16 * 4096
            }
            // fs looks at what it holds as it writes. This file is one more; any fewer, and others went.
            check((try? file.write([1], at: 0)) != nil, "and is written")
            fillers.append(Filler(file, map))
            check((try? dir.sync()) != nil, "and synced")
            gone = says(ns, "files") <= before
        }
        check(gone, "files not in use are let go")
        guard var big = try? dir.file("big"), let map = try? big.mapped() else { return check(false, "a file let go is mapped again") }
        check(holds(map.read(offset: 0, count: size), at: 0, count: size, 1), "and read again, whole")
        _ = consume big
        _ = consume fillers
    }

    /// A file held open and mapped. (An array holds no ~Copyable value.)
    final class Filler {
        let file: FsIPC.FileClient
        let map: MappedData
        init(_ file: consuming FsIPC.FileClient, _ map: MappedData) { self.file = file; self.map = map }
    }
}
