// SPDX-License-Identifier: BSD-3-Clause

// A device's DMA (D182), with no IOMMU to confine it: which platform
// devices are given a Stream and what of memory it reaches, and what
// becomes of the pages any driver host leaves attached when it ends. Its
// device may write or read them still, so they are kept until the device
// has stopped: by devmgr's own reset (a PCI function's, FunctionStop.swift)
// or power-off, or, for a device that has none, by the driver's next
// instance, which quiets its device before it answers ready (driver(6)).
// What holds them is the Stream itself, whose lease is apart from the
// windows' and the line's.

/// What a platform device's Stream reaches, by its driver's record.
public enum StreamReach: Equatable, Sendable {
  /// No Stream: the record says nothing of its DMA.
  case none
  /// All of memory: its own page tables say (`own-mmu`), or its addresses are wide enough (`dma-bits 64`).
  case all
  /// The physical memory at `base`, `size` bytes, at the device's `busBase`.
  case window(DMAWindow)

  /// Physical addresses the kernel's pages can have.
  static let addressBits: UInt32 = 52

  public static func of(_ d: DriverManifest) -> StreamReach {
    let bits = d.addressBits
    if let w = d.dmaWindow {
      guard bits < 64 else { return .window(w) }
      // The device's own addresses are what its width bounds.
      let end = UInt64(1) << bits
      guard w.busBase < end else { return .none }
      return .window(DMAWindow(base: w.base, size: min(w.size, end - w.busBase), busBase: w.busBase))
    }
    if bits < addressBits { return .window(DMAWindow(base: 0, size: UInt64(1) << bits, busBase: 0)) }
    return d.ownMMU || d.saysAddressBits ? .all : .none
  }

  /// devmgr's `status` words.
  public var note: String {
    switch self {
    case .none: return "none: its record gives no reach"
    case .all: return "all of memory: nothing confines it"
    case .window(let w):
      var out = "0x" + String(w.base, radix: 16) + "+0x" + String(w.size, radix: 16)
      if w.busBase != w.base { out += " at 0x" + String(w.busBase, radix: 16) }
      return out
    }
  }
}

/// The Streams of driver hosts that have ended, by service: each the lease
/// that ends it (devmgr's handle), kept while its device may still use the pages.
public struct KeptStreams: Sendable {
  var kept: [(service: String, lease: UInt64)] = []
  public init() {}

  /// `service`'s host has ended, its windows and line gone; its Stream's
  /// `lease`. The leases to sever now: this one and any kept before it if
  /// devmgr has `stopped` the device, none if it couldn't.
  public mutating func ended(_ service: String, lease: UInt64, stopped: Bool) -> [UInt64] {
    kept.append((service, lease))
    return stopped ? take(service) : []
  }

  /// `service`'s next instance has answered: its device was quieted first,
  /// so nothing uses an earlier one's pages. The leases to sever.
  public mutating func ready(_ service: String) -> [UInt64] { take(service) }

  /// How many of `service`'s are kept.
  public func count(_ service: String) -> Int {
    var n = 0
    for k in kept where same(k.service, service) { n += 1 }
    return n
  }

  mutating func take(_ service: String) -> [UInt64] {
    var out: [UInt64] = [], left: [(service: String, lease: UInt64)] = []
    for k in kept {
      if same(k.service, service) { out.append(k.lease) } else { left.append(k) }
    }
    kept = left
    return out
  }
}

extension DriverManifest {
  /// Whether a driver's `status` says that it failed (driver(6)).
  public static func failed(_ status: String) -> Bool {
    let word = Array("FAILED".utf8)
    var matched = 0
    for b in status.utf8 {
      if b == word[matched] { matched += 1 } else { matched = b == 0x46 ? 1 : 0 }
      if matched == word.count { return true }
    }
    return false
  }
}
