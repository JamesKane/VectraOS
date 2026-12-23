// SPDX-License-Identifier: BSD-3-Clause

// DMA memory for a driver host, through its device's Stream (ath-lease(2),
// ATTACH). A driver's allocation is one run of device addresses, so each is a
// contiguous Memory (ath-mem(2)), from the pool the kernel keeps for drivers.

import Sys

/// Memory a device reaches through its Stream: each allocation pages at
/// consecutive device addresses, mapped here and attached for the device,
/// kept for this provider's life. For a device that doesn't see the CPUs'
/// caches (`coherent: false`) it is memory no mapping caches, which no
/// system call takes a buffer in.
@safe public final class PinnedMemory: DMAMemory {
  /// Pages one ATTACH takes.
  static let attachPages: UInt64 = 512

  final class Region {
    let stream: UInt64
    let memory: Handle
    let mapping: Mapping
    let pages: UInt64
    /// The pages the stream has attached.
    var attached: UInt64 = 0
    /// The first page's device address; the others follow it.
    var bus: UInt64 = 0

    init(stream: borrowing Handle, pages: UInt64, coherent: Bool) throws(Status) {
      self.stream = stream.raw
      self.pages = pages
      memory = try Memory.contiguous(pages: pages, uncached: !coherent, stream: stream)
      mapping = try Mapping(memory, length: pages * 4096)
    }

    /// Makes every page the device's; `noMemory` if their device addresses
    /// aren't one run.
    func attach() throws(Status) {
      let h = Handle(raw: stream)  // the provider's
      var failure: Status?
      var list = [UInt64](repeating: 0, count: Int(min(pages, PinnedMemory.attachPages)))
      while attached < pages, failure == nil {
        let n = min(pages - attached, PinnedMemory.attachPages)
        list.withUnsafeMutableBufferPointer { b in
          do throws(Status) {
            _ = try unsafe Stream.attach(h, memory, offset: attached * 4096, length: n * 4096, addresses: b.baseAddress!)
          } catch { failure = error }
        }
        if failure == nil {
          if attached == 0 { bus = list[0] }
          for i in 0..<Int(n) where list[i] != bus + (attached + UInt64(i)) * 4096 { failure = .noMemory }
          attached += n
        }
      }
      _ = h.release()
      if let failure { throw failure }
    }

    deinit {
      let h = Handle(raw: stream)
      var at: UInt64 = 0
      while at < attached {
        let n = min(attached - at, PinnedMemory.attachPages)
        try? Stream.detach(h, memory, offset: at * 4096, length: n * 4096)
        at += n
      }
      _ = h.release()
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
    try r.attach()
    regions.append(r)
    return unsafe (r.mapping.address, r.bus)
  }

  /// The Memory under the allocation at device address `bus` (what
  /// `allocate` returned), a handle of its own, to lend another program
  /// the same memory: nil for an address that isn't one. The device's
  /// attachment stays the provider's.
  public func vmo(bus: UInt64) -> Handle? {
    guard let r = regions.first(where: { $0.bus == bus }) else { return nil }
    return try? r.memory.duplicate(.grant | .inspect | .mapRead | .mapWrite)
  }

  /// Gives back the allocation at device address `bus` (what `allocate`
  /// returned): detached, unmapped and its memory freed. The caller has
  /// stopped the device using it. Nothing happens for an address that isn't
  /// one.
  public func release(bus: UInt64) {
    if let i = regions.firstIndex(where: { $0.bus == bus }) { regions.remove(at: i) }
  }
}
