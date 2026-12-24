// SPDX-License-Identifier: BSD-3-Clause

// DMA memory for a driver host, through its device's Stream (ath-lease(2),
// ATTACH). A driver's allocation is one run of device addresses, so each is a
// contiguous Memory (ath-mem(2)), from the pool the kernel keeps for drivers.

import Sys

/// A Memory's pages, reachable by a device from `init` until this goes: a
/// driver's own, or another program's that is to be scanned out or drawn into.
/// Its giver can't take the pages away: one it could is `invalid`.
public final class AttachedMemory {
  /// Pages one ATTACH takes.
  static let attachPages: UInt64 = 512

  let stream: UInt64
  public let memory: Handle
  /// Each page's device address.
  public private(set) var addresses: [UInt64] = []

  /// The first `pages` pages of `memory`, whose handle needs MAP_READ and MAP_WRITE. `stream` stays open for this one's life.
  public init(_ memory: consuming Handle, pages: UInt64, stream: borrowing Handle) throws(Status) {
    self.stream = stream.raw
    self.memory = memory
    let i = try Memory.info(self.memory)
    guard !i.resizable, !i.paged, pages > 0, pages <= i.pages else { throw .invalid }
    addresses.reserveCapacity(Int(pages))
    var list = [UInt64](repeating: 0, count: Int(min(pages, Self.attachPages)))
    while UInt64(addresses.count) < pages {
      let at = UInt64(addresses.count), n = min(pages - at, Self.attachPages)
      var failure: Status?
      list.withUnsafeMutableBufferPointer { b in
        do throws(Status) {
          _ = try unsafe Stream.attach(stream, self.memory, offset: at * 4096, length: n * 4096, addresses: b.baseAddress!)
        } catch { failure = error }
      }
      if let failure { throw failure }
      addresses += list[0..<Int(n)]
    }
  }

  deinit {
    let h = Handle(raw: stream)  // the provider's
    var at = 0
    while at < addresses.count {
      let n = min(addresses.count - at, Int(Self.attachPages))
      try? Stream.detach(h, memory, offset: UInt64(at) * 4096, length: UInt64(n) * 4096)
      at += n
    }
    _ = h.release()
  }
}

/// Memory a device reaches through its Stream: each allocation pages at
/// consecutive device addresses, mapped here and attached for the device,
/// kept for this provider's life. For a device that doesn't see the CPUs'
/// caches (`coherent: false`) it is memory no mapping caches, which no
/// system call takes a buffer in.
@safe public final class PinnedMemory: DMAMemory {
  final class Region {
    let attached: AttachedMemory
    let mapping: Mapping
    /// The first page's device address; the others follow it.
    var bus: UInt64 { attached.addresses[0] }

    /// `noMemory` if the pages' device addresses aren't one run.
    init(stream: borrowing Handle, pages: UInt64, coherent: Bool) throws(Status) {
      let memory = try Memory.contiguous(pages: pages, uncached: !coherent, stream: stream)
      mapping = try Mapping(memory, length: pages * 4096)
      attached = try AttachedMemory(memory, pages: pages, stream: stream)
      for (i, a) in attached.addresses.enumerated() where a != attached.addresses[0] + UInt64(i) * 4096 { throw .noMemory }
    }
  }

  let bti: Handle
  let coherent: Bool
  var regions: [Region] = []

  /// `bti`: the device's Stream (`DeviceResources.takeBTI`).
  public init(bti: consuming Handle, coherent: Bool = true) {
    self.bti = bti
    self.coherent = coherent
  }

  deinit { regions = [] }  // while the Stream is still open

  public func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64) {
    let r = try Region(stream: bti, pages: UInt64(max((bytes + 4095) / 4096, 1)), coherent: coherent)
    regions.append(r)
    return unsafe (r.mapping.address, r.bus)
  }

  /// The Memory under the allocation at device address `bus` (what
  /// `allocate` returned), a handle of its own, to lend another program
  /// the same memory: nil for an address that isn't one. The device's
  /// attachment stays the provider's.
  public func vmo(bus: UInt64) -> Handle? {
    guard let r = regions.first(where: { $0.bus == bus }) else { return nil }
    return try? r.attached.memory.duplicate(.grant | .inspect | .mapRead | .mapWrite)
  }

  /// Pages the device reaches one by one, each at an address of its own (`AttachedMemory.addresses`), zeroed and as coherent as this
  /// provider's: for a device with page tables of its own. They are the caller's, given back when it lets go.
  public func attach(pages: UInt64) throws(Status) -> AttachedMemory {
    try AttachedMemory(coherent ? try Memory.create(pages: pages) : try Memory.uncached(pages: pages, stream: bti), pages: pages, stream: bti)
  }

  /// Another program's Memory, the same way, as `AttachedMemory.init` takes it.
  public func attach(_ memory: consuming Handle, pages: UInt64) throws(Status) -> AttachedMemory {
    try AttachedMemory(memory, pages: pages, stream: bti)
  }

  /// Gives back the allocation at device address `bus` (what `allocate`
  /// returned): detached, unmapped and its memory freed. The caller has
  /// stopped the device using it. Nothing happens for an address that isn't
  /// one.
  public func release(bus: UInt64) {
    if let i = regions.firstIndex(where: { $0.bus == bus }) { regions.remove(at: i) }
  }
}
