// SPDX-License-Identifier: BSD-3-Clause

// DMA memory for a driver host, through its device's Stream (ath-lease(2),
// ATTACH). The kernel makes a Memory of whatever frames are free, and a
// driver's allocation is one run of device addresses, so an allocation
// whose frames aren't a run is set aside and made again, from other frames.

import Sys

/// Memory a device reaches through its Stream: each allocation pages at
/// consecutive device addresses, mapped here and attached for the device,
/// kept for this provider's life. The kernel maps memory cached, so a
/// device whose DMA isn't coherent can't be given any (`coherent: false`:
/// `allocate` is `notSupported`).
@safe public final class PinnedMemory: DMAMemory {
  /// Pages one ATTACH takes.
  static let attachPages: UInt64 = 512
  /// How often an allocation is made again before it is `noMemory`.
  static let attempts = 10
  /// The most pages one of those has, for an allocation smaller than half that.
  static let searchPages = 1024

  final class Region {
    let stream: UInt64
    let memory: Handle
    let mapping: Mapping
    let pages: UInt64
    /// The pages the stream has attached, and each one's device address.
    var attached: UInt64 = 0
    var addresses: [UInt64] = []
    /// The first page of the allocation, a run of consecutive addresses.
    var first = 0

    init(stream: UInt64, pages: UInt64) throws(Status) {
      self.stream = stream
      self.pages = pages
      memory = try Memory.create(pages: pages, eager: true)
      mapping = try Mapping(memory, length: pages * 4096)
    }

    /// Makes every page the device's.
    func attach() throws(Status) {
      let h = Handle(raw: stream)  // the provider's
      var failure: Status?
      while attached < pages, failure == nil {
        let n = min(pages - attached, PinnedMemory.attachPages)
        var list = [UInt64](repeating: 0, count: Int(n))
        list.withUnsafeMutableBufferPointer { b in
          do throws(Status) {
            _ = try unsafe Stream.attach(h, memory, offset: attached * 4096, length: n * 4096, addresses: b.baseAddress!)
          } catch { failure = error }
        }
        if failure == nil {
          addresses += list
          attached += n
        }
      }
      _ = h.release()
      if let failure { throw failure }
    }

    /// Finds `count` pages at consecutive device addresses, each `step`
    /// after the last (4096), or before it (-4096).
    func findRun(_ count: Int, step: Int64 = 4096) -> Bool {
      var run = 0
      for i in addresses.indices {
        run = i > 0 && addresses[i] == addresses[i - 1] &+ UInt64(bitPattern: step) ? run + 1 : 1
        if run == count {
          first = i + 1 - count
          return true
        }
      }
      return false
    }

    var bus: UInt64 { addresses[first] }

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
    guard coherent else { throw .notSupported }
    let count = max((bytes + 4095) / 4096, 1)
    // The ones that weren't a run hold their frames until another is found,
    // and each is larger than the last, to reach past frames freed in small
    // pieces. The kernel gives frames back out in the reverse of the order
    // they were freed in, so a run downwards, freed, is made again upwards.
    var others: [Region] = []
    for attempt in 0..<Self.attempts {
      let r = try Region(stream: bti.raw, pages: UInt64(min(count << attempt, max(2 * count, Self.searchPages))))
      try r.attach()
      if r.findRun(count) {
        regions.append(r)
        return unsafe (r.mapping.address + r.first * 4096, r.bus)
      }
      if !r.findRun(count, step: -4096) { others.append(r) }
    }
    throw .noMemory
  }

  /// The Memory under the allocation at device address `bus` (what
  /// `allocate` returned), a handle of its own, to lend another program
  /// the same memory: nil for an address that isn't one, or one that isn't
  /// its Memory's first page. The device's attachment stays the provider's.
  public func vmo(bus: UInt64) -> Handle? {
    guard let r = regions.first(where: { $0.bus == bus }), r.first == 0 else { return nil }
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
