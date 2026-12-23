// SPDX-License-Identifier: BSD-3-Clause

// Where a context's blobs go (Chunks.swift).

import Testing
import VirtioGPU

@Suite struct ChunkTests {
  static let unit = BlobChunks.unit

  @Test func rangesMergeWhateverTheOrderTheyComeBackIn() {
    for order in [[0, 1, 2], [2, 1, 0], [0, 2, 1], [1, 0, 2]] {
      var r = RangeList(size: 3 * 4096)
      let at = [r.take(4096)!, r.take(4096)!, r.take(4096)!]
      let none = r.take(4096)
      #expect(at == [0, 4096, 8192] && none == nil)
      for k in order { r.give(at[k], 4096) }
      #expect(r.free.count == 1 && r.free[0].offset == 0 && r.free[0].size == 3 * 4096)
    }
  }

  @Test func blobsShareAChunkAndItGoesWithItsLast() {
    var region = RangeList(size: 4 * Self.unit)
    var c = BlobChunks()
    var places: [BlobChunks.Place] = []
    for _ in 0..<100 {
      let p = c.place(5000, cache: c.last, region: &region)!
      let stays = c.settle(p, cache: 1)
      #expect(stays && p.size == 8192)
      places.append(p)
    }
    #expect(c.chunks.count == 1)
    var seen: [UInt64] = []
    for p in places { seen.append(p.offset) }
    #expect(Set(seen).count == 100)
    for p in places.dropLast() {
      let still = c.remove(p) == nil
      #expect(still)
    }
    let gone = c.remove(places[99])
    #expect(gone?.offset == 0 && gone?.size == Self.unit && c.chunks.isEmpty)
    // The region has it back when the driver says so, after its Window.
    #expect(region.free[0].offset == Self.unit)
    region.give(gone!.offset, gone!.size)
    #expect(region.free.count == 1 && region.free[0].size == 4 * Self.unit)
  }

  @Test func aBlobOfAnotherCacheTypeMovesToAChunkOfItsOwn() {
    var region = RangeList(size: 4 * Self.unit)
    var c = BlobChunks()
    let a = c.place(4096, cache: c.last, region: &region)!
    let first = c.settle(a, cache: 1)
    #expect(first)
    let wrong = c.place(4096, cache: c.last, region: &region)!
    let stays = c.settle(wrong, cache: 3)
    #expect(wrong.chunk == a.chunk && !stays)
    let still = c.remove(wrong) == nil
    #expect(still)
    let b = c.place(4096, cache: 3, region: &region)!
    let settled = c.settle(b, cache: 3)
    #expect(b.chunk != a.chunk && settled)
    // The next follows the last; one of the first kind goes back to the first chunk.
    let next = c.place(4096, cache: c.last, region: &region)!, back = c.place(4096, cache: 1, region: &region)!
    #expect(next.chunk == b.chunk && back.chunk == a.chunk)
    #expect(c.chunks.count == 2)
  }

  @Test func aLargeBlobIsOneRunAndAFullRegionIsSaid() {
    var region = RangeList(size: 4 * Self.unit)
    var c = BlobChunks()
    let p = c.place(2 * Self.unit + 1, cache: nil, region: &region)!
    let settled = c.settle(p, cache: 1)
    #expect(c.chunk(p.chunk)?.size == 3 * Self.unit && settled)
    // What is left of it serves small ones.
    let small = c.place(4096, cache: 1, region: &region)
    #expect(small?.chunk == p.chunk)
    let full = c.place(2 * Self.unit, cache: 1, region: &region) == nil
    #expect(full)
    #expect(region.free[0].size == Self.unit)
  }

  @Test func twoContextsShareNoChunk() {
    var region = RangeList(size: 4 * Self.unit)
    var a = BlobChunks(), b = BlobChunks()
    let p = a.place(4096, cache: nil, region: &region)!, q = b.place(4096, cache: nil, region: &region)!
    let x = a.regionOffset(p), y = b.regionOffset(q)
    #expect(x / Self.unit != y / Self.unit)
  }
}
