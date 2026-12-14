// SPDX-License-Identifier: BSD-3-Clause

// DMA memory for a driver host (M3i).

import Sys

/// Memory a device reaches: zeroed bytes in this process and the address
/// the device uses for them, kept for the provider's life.
public protocol DMAMemory: AnyObject {
  func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64)
  /// The VMO under the allocation at `bus`, to lend: nil if there is none
  /// to lend.
  func vmo(bus: UInt64) -> Handle?
}

extension DMAMemory {
  public func vmo(bus: UInt64) -> Handle? { nil }
}

/// Memory a device reaches through its BTI (croi K9e): each allocation a
/// contiguous VMO, mapped here and pinned for the device, kept for this
/// provider's life (the pins end with it; croi quarantines what is still
/// pinned when a process dies). For a device whose DMA isn't cache
/// coherent (ACPI's _CCA 0, devmgr's `--noncoherent`), `coherent: false`
/// maps it write-combining, Arm's Normal non-cacheable, as Linux's
/// coherent allocations are for such a device: what either side writes
/// is in memory once a barrier (croi_dma_barrier) orders it.
@safe public final class PinnedMemory: DMAMemory {
  final class Region {
    let mapping: Mapping
    let pmt: UInt32
    let vmo: Handle
    let bus: UInt64
    init(mapping: consuming Mapping, pmt: UInt32, vmo: consuming Handle, bus: UInt64) {
      self.mapping = mapping
      self.pmt = pmt
      self.vmo = vmo
      self.bus = bus
    }
    deinit { try? DMA.unpin(pmt: pmt) }
  }

  let bti: Handle
  let coherent: Bool
  var regions: [Region] = []

  public init(bti: consuming Handle, coherent: Bool = true) {
    self.bti = bti
    self.coherent = coherent
  }

  public func allocate(bytes: Int) throws(Status) -> (pointer: UnsafeMutableRawPointer, bus: UInt64) {
    let size = (bytes + 4095) & ~4095
    let vmo = try DMA.contiguousVMO(bti: bti, size: size)
    // Before it is mapped or pinned: the kernel cleans its cached lines.
    if !coherent { try VMO.setCachePolicy(vmo, .writeCombining) }
    let mapping = try VMO.map(vmo, length: size)
    let pinned = try DMA.pin(bti, vmo, offset: 0, size: size, options: [.read, .write, .contiguous], count: 1)
    unsafe mapping.address.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    let pointer = unsafe mapping.address
    regions.append(Region(mapping: mapping, pmt: pinned.pmt, vmo: vmo, bus: pinned.addresses[0]))
    return unsafe (pointer, pinned.addresses[0])
  }

  /// The VMO under the allocation at device address `bus` (what
  /// `allocate` returned), a handle of its own, to lend another process
  /// the same memory (an audio stream's buffer, D180): nil for an address
  /// that isn't one. The device's pin stays the provider's.
  public func vmo(bus: UInt64) -> Handle? {
    guard let r = regions.first(where: { $0.bus == bus }) else { return nil }
    return try? r.vmo.duplicate()
  }

  /// Pins a VMO of the caller's for the device, a page to an address (its
  /// memory is the caller's: its mappings, its cache policy, its lifetime).
  /// Unpin with `DMA.unpin(pmt:)`. `size` bytes from `offset`; the kernel takes at most 32768 pages in one pin. A VMO
  /// another program supplied may be pager-backed: a page its pager would have to supply is SHOULD_WAIT, never a wait
  /// that stalls this driver.
  public func pin(_ vmo: borrowing Handle, offset: Int = 0, size: Int) throws(Status) -> (pmt: UInt32, addresses: [UInt64]) {
    try DMA.pin(bti, vmo, offset: offset, size: size, options: [.read, .write, .noWait], count: size / 4096)
  }

  /// Gives back the allocation at device address `bus` (what `allocate`
  /// returned): unpinned, unmapped and its memory freed. The caller has
  /// stopped the device using it. Nothing happens for an address that isn't
  /// one.
  public func release(bus: UInt64) {
    if let i = regions.firstIndex(where: { $0.bus == bus }) { regions.remove(at: i) }
  }
}
