// SPDX-License-Identifier: BSD-3-Clause

import KernelPlace
import Testing

@Suite struct KernelPlaceTests {
    static let mib: UInt64 = 1 << 20, gib: UInt64 = 1 << 30

    static func place(_ low: KernelPlace.Low, _ ranges: [(UInt64, UInt64)]) -> UInt64? {
        var forward = KernelPlace(low: low), backward = KernelPlace(low: low)
        for (start, end) in ranges { forward.offer(start, end - start) }
        for (start, end) in ranges.reversed() { backward.offer(start, end - start) }
        #expect(forward.base == backward.base, "the firmware's order says nothing")
        return forward.base
    }

    @Test func fourGiBWhereItIsFree() {
        #expect(Self.place(.arm64, [(2 * Self.gib, 4 * Self.gib), (4 * Self.gib, 16 * Self.gib)]) == 4 * Self.gib)
        #expect(Self.place(.amd64, [(Self.mib, 2 * Self.gib), (4 * Self.gib, 6 * Self.gib)]) == 4 * Self.gib)
        #expect(Self.place(.arm64, [(Self.gib, 9 * Self.gib)]) == 4 * Self.gib, "a range that begins below it")
    }

    @Test func theLowestAboveIt() {
        let g = Self.gib, m = Self.mib
        #expect(Self.place(.arm64, [(4 * g + 4096, 5 * g)]) == 4 * g + 2 * m, "2 MiB aligned")
        #expect(Self.place(.arm64, [(4 * g, 4 * g + 7 * m), (6 * g, 7 * g), (5 * g + 2 * m, 5 * g + 10 * m)]) == 5 * g + 2 * m, "the first range is too small")
        #expect(Self.place(.amd64, [(5 * g - 6 * m, 5 * g + 8 * m)]) == 5 * g, "inside one GiB")
        #expect(Self.place(.amd64, [(5 * g - 6 * m, 5 * g + 7 * m)]) == nil, "no block of it is inside one GiB")
        #expect(Self.place(.arm64, [(128 * g - 8 * m, 140 * g)]) == 128 * g - 8 * m)
        #expect(Self.place(.arm64, [(128 * g - 6 * m, 140 * g)]) == nil, "programs' addresses start at 128 GiB")
    }

    @Test func theHighestBelowWithNoneAbove() {
        let g = Self.gib, m = Self.mib
        #expect(Self.place(.amd64, [(m, 640 * m), (700 * m, 2 * g)]) == 2 * g - 8 * m)
        #expect(Self.place(.amd64, [(m, 2 * g), (2 * g, 3 * g)]) == 2 * g - 8 * m, "GiB 2 and 3 are uncached")
        #expect(Self.place(.amd64, [(m, 24 * m)]) == 16 * m)
        #expect(Self.place(.amd64, [(m, 24 * m - 4096)]) == nil, "nothing below 16 MiB")
        #expect(Self.place(.arm64, [(g, 3 * g - 4096)]) == 3 * g - 10 * m, "2 MiB aligned, downwards")
        #expect(Self.place(.arm64, [(g, 2 * g + 6 * m)]) == 2 * g - 8 * m, "inside one GiB")
        #expect(Self.place(.arm64, [(0, g)]) == nil, "GiB 0 is devices")
        #expect(Self.place(.arm64, [(0, 2 * g), (4 * g, 4 * g + 4 * m)]) == 2 * g - 8 * m, "above 4 GiB there is too little")
    }

    @Test func noRangeOrAWrongOne() {
        #expect(Self.place(.arm64, []) == nil)
        var place = KernelPlace(low: .amd64)
        place.offer(4 << 30, 0)
        place.offer(.max - 4095, .max)
        #expect(place.base == nil)
        place.offer(5 << 30, .max)
        #expect(place.base == 5 << 30, "a size past the end of the address space is cut, not trapped on")
    }

    /// Every place in a map of small pieces: free, aligned, inside one GiB, and no lower one was passed over.
    @Test func againstEveryBlock() {
        let step: UInt64 = 2 << 20, blocks: UInt64 = 1024                      // two GiB from 4 GiB
        var seed: UInt64 = 7
        for _ in 0..<200 {
            var ranges: [(UInt64, UInt64)] = [], at = 4 * Self.gib + 900 * step / 2
            while at < 4 * Self.gib + blocks * step {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let free = (seed >> 33) % (6 * step), gap = 4096 + (seed >> 50) % step
                ranges.append((at & ~4095, (at + free) & ~4095)); at += free + gap
            }
            let expected = (0..<blocks).map { 4 * Self.gib + $0 * step }.first { b in
                b / Self.gib == (b + KernelPlace.bytes - 1) / Self.gib && ranges.contains { $0.0 <= b && b + KernelPlace.bytes <= $0.1 }
            }
            #expect(Self.place(.arm64, ranges) == expected)
        }
    }
}
