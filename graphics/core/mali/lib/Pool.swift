// SPDX-License-Identifier: BSD-3-Clause

// Small regions share buffers (gpucore(2), "The Mali backend"): each buffer of the driver's is a Memory with a mapping of its own in this process,
// and a process can hold only so many. A region of up to 1 MiB that nothing outside this device can be given is a slice of a 4 MiB chunk, in whole
// pages of the GPU, for as long as it lives; the arena (Arena.swift) does the same for what one submission needs. What another process is given,
// an exportable memory or a scanout image, keeps a buffer of its own, or its receiver would have its neighbours too.

import GPUCore

#if canImport(MaliCore)
  import MaliCore
#endif

/// Part of a pool's chunk, as a buffer. It can't be exported.
final class PoolSlice: MaliBuffer {
  let chunk: any MaliBuffer
  let offset: Int
  let size: Int
  init(_ chunk: any MaliBuffer, offset: Int, size: Int) {
    self.chunk = chunk
    self.offset = offset
    self.size = size
  }
  var pointer: UnsafeMutableRawPointer { unsafe chunk.pointer.advanced(by: offset) }
  func store(_ value: UInt64, at offset: Int) { chunk.store(value, at: self.offset + offset) }
  var cpuCached: Bool { chunk.cpuCached }
  /// (The whole chunk: its neighbours' dirty lines are written back a little early.)
  func cleanInvalidate() { chunk.cleanInvalidate() }
  func exportVMO() -> UInt64? { nil }
}

struct RegionPool {
  /// How a chunk is bound and mapped: regions that differ in it share none.
  struct Kind: Equatable {
    var window: Bool
    var cpuCached: Bool
    var gpuCacheable: Bool
  }
  final class Chunk {
    let region: Region
    let kind: Kind
    /// What is free, lowest first, none touching the next.
    var free: [(offset: Int, size: Int)]
    /// The end of what has been handed out before, which is not zero any more.
    var used = 0
    var live = 0
    init(_ region: Region, _ kind: Kind) {
      self.region = region
      self.kind = kind
      free = []
      free.append((offset: 0, size: region.size))
    }

    func take(_ size: Int) -> Int? {
      guard let i = free.firstIndex(where: { $0.size >= size }) else { return nil }
      let offset = free[i].offset
      if free[i].size == size { free.remove(at: i) } else { free[i] = (offset + size, free[i].size - size) }
      live += 1
      return offset
    }

    func give(_ offset: Int, _ size: Int) {
      var i = 0
      while i < free.count && free[i].offset < offset { i += 1 }
      free.insert((offset, size), at: i)
      if i + 1 < free.count && free[i].offset + free[i].size == free[i + 1].offset {
        free[i].size += free[i + 1].size
        free.remove(at: i + 1)
      }
      if i > 0 && free[i - 1].offset + free[i - 1].size == free[i].offset {
        free[i - 1].size += free[i].size
        free.remove(at: i)
      }
      live -= 1
    }
  }
  var chunks: [Chunk] = []
  static let chunkBytes = 4 << 20
  /// A larger region has a buffer of its own.
  static let largest = 1 << 20
}

extension MaliDevice {
  /// A region of `size` bytes, whole pages and zero, in a chunk of its kind.
  func pooled(_ size: Int, _ kind: RegionPool.Kind) throws(GPUError) -> Region {
    func carve(_ c: RegionPool.Chunk) -> Region? {
      guard let at = c.take(size) else { return nil }
      let slice = PoolSlice(c.region.buffer, offset: at, size: size)
      // A buffer of its own would come zeroed: so does a place used before.
      let stale = min(c.used, at + size) - at
      if stale > 0 { unsafe slice.pointer.initializeMemory(as: UInt8.self, repeating: 0, count: stale) }
      c.used = max(c.used, at + size)
      return Region(buffer: slice, address: c.region.address + UInt64(at), size: size, pool: c)
    }
    for c in pool.chunks where c.kind == kind { if let r = carve(c) { return r } }
    let own = try makeRegion(RegionPool.chunkBytes, window: kind.window, cpuCached: kind.cpuCached, gpuCacheable: kind.gpuCacheable, own: true)
    let c = RegionPool.Chunk(own, kind)
    pool.chunks.append(c)
    guard let r = carve(c) else { throw .invalid("a region of \(size) bytes in a new chunk") }
    return r
  }

  /// A slice given back; its chunk goes with its last, unless it is the only one of its kind.
  func unpool(_ r: Region, _ c: RegionPool.Chunk) {
    c.give(Int(r.address - c.region.address), r.size)
    guard c.live == 0 else { return }
    var others = 0
    for o in pool.chunks where o !== c && o.kind == c.kind { others += 1 }
    guard others > 0 else { return }
    pool.chunks.removeAll { $0 === c }
    release([c.region])
  }
}
