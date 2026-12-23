// SPDX-License-Identifier: BSD-3-Clause

import Fs
import IPC
import Node
import Sys

/// Files mapped from the fs service (its `map`), whose pages it brings in as
/// they are touched. It runs in two boots of one disk: the first makes the
/// files and reads them while fs has their pages, the second reads them cold,
/// so that each page comes by this program's own fault.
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
            print("swift: files cold passed")
        } else {
            guard var dir = try? data.makeDirectory("fstest") else { return check(false, "a directory is made") }
            warm(&dir)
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
}
