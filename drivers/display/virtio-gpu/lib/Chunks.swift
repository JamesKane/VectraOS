// SPDX-License-Identifier: BSD-3-Clause

// Where blobs go in the device's host-visible region. A context is given chunks of it, 16 MiB each or a whole number of them for a larger
// blob, and its blobs share them: a chunk is one Window, so what a client maps and what the system counts is a chunk, not a blob. All of a chunk
// is one context's, and is cached one way, which the host says as it maps a blob; the driver asks for a place, maps, and settles or moves.

/// Ranges not in use, lowest first, none touching the next.
public struct RangeList: Sendable {
  public private(set) var free: [(offset: UInt64, size: UInt64)]

  public init(size: UInt64) {
    free = []
    if size > 0 { free.append((offset: 0, size: size)) }
  }

  /// The first `size` bytes free in one piece.
  public mutating func take(_ size: UInt64) -> UInt64? {
    guard size > 0, let i = free.firstIndex(where: { $0.size >= size }) else { return nil }
    let offset = free[i].offset
    if free[i].size == size { free.remove(at: i) } else { free[i] = (offset + size, free[i].size - size) }
    return offset
  }

  public mutating func give(_ offset: UInt64, _ size: UInt64) {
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
  }
}

/// One context's chunks.
public struct BlobChunks: Sendable {
  public static let unit: UInt64 = 16 << 20

  public struct Chunk: Sendable {
    public let id: UInt32
    /// Its part of the region.
    public let offset: UInt64
    public let size: UInt64
    /// How it is cached, once the host has said it of its first blob.
    public fileprivate(set) var cache: UInt32?
    fileprivate var ranges: RangeList
    fileprivate var blobs = 0
  }

  /// A blob's place: `offset` in its chunk, whole pages.
  public struct Place: Equatable, Sendable {
    public let chunk: UInt32
    public let offset: UInt64
    public let size: UInt64
  }

  public private(set) var chunks: [Chunk] = []
  /// How the last blob was cached: the next is tried in a chunk of that.
  public private(set) var last: UInt32?
  private var next: UInt32 = 1

  public init() {}

  public func chunk(_ id: UInt32) -> Chunk? { chunks.first { $0.id == id } }

  /// Where the region has the blob placed there.
  public func regionOffset(_ p: Place) -> UInt64 { (chunk(p.chunk)?.offset ?? 0) + p.offset }

  /// A place for `size` bytes in a chunk cached as `cache`, or in a new one taken from `region`; nil when that has no room.
  public mutating func place(_ size: UInt64, cache: UInt32?, region: inout RangeList) -> Place? {
    guard size > 0, size <= 1 << 40 else { return nil }
    let pages = (size + 4095) & ~4095
    if let cache {
      for i in chunks.indices where chunks[i].cache == cache {
        guard let at = chunks[i].ranges.take(pages) else { continue }
        chunks[i].blobs += 1
        return Place(chunk: chunks[i].id, offset: at, size: pages)
      }
    }
    let whole = (pages + Self.unit - 1) / Self.unit * Self.unit
    guard let offset = region.take(whole) else { return nil }
    var c = Chunk(id: next, offset: offset, size: whole, cache: nil, ranges: RangeList(size: whole))
    next += 1
    _ = c.ranges.take(pages)
    c.blobs = 1
    chunks.append(c)
    return Place(chunk: c.id, offset: 0, size: pages)
  }

  /// The host mapped the blob at `p` cached as `cache`: whether it may stay. A new chunk takes that as its own.
  public mutating func settle(_ p: Place, cache: UInt32) -> Bool {
    guard let i = chunks.firstIndex(where: { $0.id == p.chunk }) else { return false }
    last = cache
    if chunks[i].cache == nil { chunks[i].cache = cache }
    return chunks[i].cache == cache
  }

  /// The blob at `p` is gone. Its chunk, if that was its last: no longer the context's, and the region's again (`RangeList.give`) once its
  /// Window is destroyed, not before.
  public mutating func remove(_ p: Place) -> Chunk? {
    guard let i = chunks.firstIndex(where: { $0.id == p.chunk }) else { return nil }
    chunks[i].ranges.give(p.offset, p.size)
    chunks[i].blobs -= 1
    return chunks[i].blobs == 0 ? chunks.remove(at: i) : nil
  }
}
