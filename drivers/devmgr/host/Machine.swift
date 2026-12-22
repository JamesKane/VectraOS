// SPDX-License-Identifier: BSD-3-Clause

// The machine under devmgr as the frozen Croi Sys has it, for the host's
// tests: physical memory a page at a time (croi refuses a VMO only partly
// over firmware memory, and maps firmware memory cached and the rest as
// devices), I/O ports requested as AML first touches them, the boot data's
// items, and PCI configuration space over ECAM. ../native is the other half,
// over Athanor's leases.

import PCI
import Sys
import CroiMMIO

/// Physical memory through pages mapped as first touched, under devmgr's
/// MMIO ranged root (which stays its owner's), kept for the process's life.
public final class PhysicalMemory: @unchecked Sendable {
  final class Page {
    let base: UInt64
    let mapping: Mapping
    init(base: UInt64, mapping: consuming Mapping) {
      self.base = base
      self.mapping = mapping
    }
  }

  let root: UInt32
  let lock = Lock()
  /// By base, ascending.
  var pages: [Page] = []
  /// Pages croi refused, not asked again.
  var refused: [UInt64] = []

  public init(mmioRoot: UInt32) { root = mmioRoot }

  /// The exclusive resource devmgr granted a host over a page, a new
  /// handle the mapper closes (PageLedger.resource(covering:)): AML
  /// that reaches a granted page maps it through that, since the kernel
  /// refuses a second resource on it.
  public var granted: (@Sendable (UInt64) -> UInt32?)?

  public var mappedPages: Int { lock.withLock { pages.count } }

  /// The page holding `address`, mapped; nil if croi refuses it (RAM).
  func page(_ address: UInt64) -> Page? {
    let base = address & ~4095
    return lock.withLock { () -> Page? in
      var lo = 0, hi = pages.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if pages[mid].base < base { lo = mid + 1 } else { hi = mid }
      }
      if lo < pages.count, pages[lo].base == base { return pages[lo] }
      if refused.contains(base) { return nil }
      guard let mapping = try? map(base) else {
        refused.append(base)
        return nil
      }
      let page = Page(base: base, mapping: mapping)
      pages.insert(page, at: lo)
      return page
    }
  }

  func map(_ base: UInt64) throws(Status) -> Mapping {
    if let raw = granted?(base) {
      let resource = Handle(raw: raw)
      return try VMO.map(try VMO.physical(resource: resource, address: base, size: 4096), length: 4096)
    }
    let parent = Handle(raw: root)
    let resource: Handle
    do throws(Status) {
      resource = try Sys.Resource.create(parent: parent, kind: .mmio, base: base, size: 4096, name: "acpi")
    } catch {
      _ = parent.release()
      throw error
    }
    _ = parent.release()
    return try VMO.map(try VMO.physical(resource: resource, address: base, size: 4096), length: 4096)
  }

  /// `count` bytes from `address` (firmware tables), or nil if any page is refused.
  public func bytes(_ address: UInt64, _ count: Int) -> [UInt8]? {
    var out: [UInt8] = []
    out.reserveCapacity(count)
    var at = address
    while out.count < count {
      guard let p = page(at) else { return nil }
      let offset = Int(at - p.base), n = min(4096 - offset, count - out.count)
      for i in 0..<n { out.append(load(p, offset + i, 1).map { UInt8(truncatingIfNeeded: $0) } ?? 0xFF) }
      at += UInt64(n)
    }
    return out
  }

  /// A read of 1, 2, 4 or 8 bytes; one crossing a page is read a byte at a time.
  public func read(_ address: UInt64, width: Int) -> UInt64? {
    if Int(address & 4095) + width > 4096 {
      var v: UInt64 = 0
      for i in 0..<width {
        guard let b = read(address + UInt64(i), width: 1) else { return nil }
        v |= b << (8 * UInt64(i))
      }
      return v
    }
    guard let p = page(address) else { return nil }
    return load(p, Int(address - p.base), width)
  }

  public func write(_ address: UInt64, width: Int, _ value: UInt64) -> Bool {
    if Int(address & 4095) + width > 4096 {
      for i in 0..<width where !write(address + UInt64(i), width: 1, value >> (8 * UInt64(i))) { return false }
      return true
    }
    guard let p = page(address) else { return false }
    let at = unsafe UInt64(UInt(bitPattern: p.mapping.address)) + (address - p.base)
    switch width {
    case 1: croi_mmio_write8(at, UInt8(truncatingIfNeeded: value))
    case 2: croi_mmio_write16(at, UInt16(truncatingIfNeeded: value))
    case 4: croi_mmio_write32(at, UInt32(truncatingIfNeeded: value))
    case 8: croi_mmio_write64(at, value)
    default: return false
    }
    return true
  }

  func load(_ p: Page, _ offset: Int, _ width: Int) -> UInt64? {
    let at = unsafe UInt64(UInt(bitPattern: p.mapping.address)) + UInt64(offset)
    switch width {
    case 1: return UInt64(croi_mmio_read8(at))
    case 2: return UInt64(croi_mmio_read16(at))
    case 4: return UInt64(croi_mmio_read32(at))
    case 8: return croi_mmio_read64(at)
    default: return nil
    }
  }
}

/// I/O ports (amd64), each range requested under devmgr's IOPORT ranged
/// root the first time AML touches it. croi refuses some (the 8259s, its
/// console's UART): an access there fails, as an unhandled region does.
public final class PortSpace: @unchecked Sendable {
  let root: UInt32
  let lock = Lock()
  var granted: [(base: UInt16, count: UInt16, resource: UInt32)] = []

  public init(ioportRoot: UInt32) { root = ioportRoot }

  deinit { for g in granted { close(raw: g.resource) } }

  func open(_ port: UInt16, _ width: Int) -> Bool {
    lock.withLock { () -> Bool in
      if granted.contains(where: { port >= $0.base && Int(port) + width <= Int($0.base) + Int($0.count) }) { return true }
      let parent = Handle(raw: root)
      let made = try? Sys.Resource.create(parent: parent, kind: .ioport, base: UInt64(port), size: UInt64(width),
                                          name: "acpi")
      _ = parent.release()
      guard let made else { return false }
      guard (try? IOPorts.request(made, base: port, count: UInt16(width))) != nil else { return false }
      granted.append((port, UInt16(width), made.release()))
      return true
    }
  }

  public func read(_ port: UInt16, width: Int) -> UInt32? {
    guard open(port, width) else { return nil }
    return IOPorts.read(port, width: width)
  }

  public func write(_ port: UInt16, width: Int, _ value: UInt32) -> Bool {
    guard open(port, width) else { return false }
    IOPorts.write(port, width: width, value)
    return true
  }
}

/// The RSDP's physical address: the boot data's ACPI_RSDP item (zbi.h).
public func rsdpAddress(bootData: borrowing Handle) -> UInt64? {
  guard let b = bootDataItem(bootData, type: 0x5044_5352), b.count == 8 else { return nil }  // "RSDP"
  return b.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
}

/// The flattened devicetree the loader made the tables from (D154): the
/// boot data's DEVICETREE item, on a machine whose firmware gave only a
/// tree.
public func devicetree(bootData: borrowing Handle) -> [UInt8]? {
  bootDataItem(bootData, type: 0xd00d_feed)
}

/// The payload of the boot data's first item of `type`, read through a
/// mapping of the boot data VMO.
func bootDataItem(_ bootData: borrowing Handle, type wanted: UInt32) -> [UInt8]? {
  guard let size = try? VMO.size(bootData), let m = try? VMO.map(bootData, length: size, writable: false) else {
    return nil
  }
  let header = 32
  var at = header  // past the container's own
  while at + header <= size {
    let type = m.load(UInt32.self, at: at)
    let length = Int(m.load(UInt32.self, at: at + 4))
    if type == wanted { return at + header + length <= size ? m.read(at: at + header, count: length) : nil }
    at += header + ((length + 7) & ~7)
  }
  return nil
}

/// A segment's ECAM, each bus's 1 MiB mapped (uncached, as device memory)
/// the first time it is touched, under devmgr's MMIO ranged root (which
/// stays its owner's): a 256-bus window mapped at once took 145 ms under
/// arm64's TCG (V2 7b). A bus that can't be mapped reads as all ones.
public final class ECAMWindows: ConfigSpace, @unchecked Sendable {
  final class Bus {
    let number: UInt8
    let mapping: Mapping
    let ecam: ECAM
    init(number: UInt8, mapping: consuming Mapping) {
      self.number = number
      ecam = unsafe ECAM(unsafe: mapping.address, segment: 0, startBus: number, endBus: number)
      self.mapping = mapping
    }
  }

  /// One of the MCFG's windows: bus 0's physical address (its base), and
  /// the buses it decodes. A segment can have several, one a host bridge:
  /// the CIX Sky1's three hosts decode buses 192, 96 and 48 up.
  public struct Window: Sendable {
    public let base: UInt64
    public let startBus: UInt8
    public let endBus: UInt8
    public init(base: UInt64, startBus: UInt8, endBus: UInt8) {
      self.base = base
      self.startBus = startBus
      self.endBus = endBus
    }
  }

  let root: UInt32
  public let windows: [Window]
  let lock = Lock()
  var buses: [Bus] = []
  var refused: [UInt8] = []

  public init(mmioRoot: UInt32, windows: [Window]) {
    root = mmioRoot
    self.windows = windows
  }

  /// How many buses have been mapped.
  public var mappedBuses: Int { lock.withLock { buses.count } }

  public func window(_ number: UInt8) -> Window? { windows.first { number >= $0.startBus && number <= $0.endBus } }

  func bus(_ number: UInt8) -> ECAM? {
    guard window(number) != nil else { return nil }
    return lock.withLock { () -> ECAM? in
      if let b = buses.first(where: { $0.number == number }) { return b.ecam }
      if refused.contains(number) { return nil }
      guard let mapping = try? map(number) else {
        refused.append(number)
        return nil
      }
      let b = Bus(number: number, mapping: mapping)
      buses.append(b)
      return b.ecam
    }
  }

  func map(_ number: UInt8) throws(Status) -> Mapping {
    guard let w = window(number) else { throw .outOfRange }
    let address = w.base + UInt64(ECAM.offset(bus: Int(number), device: 0, function: 0))
    let size = ECAM.size(buses: 1)
    let parent = Handle(raw: root)  // the caller's
    let resource: Handle
    do throws(Status) {
      resource = try Sys.Resource.create(parent: parent, kind: .mmio, base: address, size: UInt64(size), name: "ecam")
    } catch {
      _ = parent.release()
      throw error
    }
    _ = parent.release()
    let vmo = try VMO.physical(resource: resource, address: address, size: size)
    try VMO.setCachePolicy(vmo, .uncachedDevice)
    return try VMO.map(vmo, length: size)
  }

  public func read(_ f: FunctionAddress, _ offset: Int, width: Int) -> UInt32 {
    guard f.segment == 0, let ecam = bus(f.bus) else { return UInt32.max >> (32 - 8 * min(max(width, 1), 4)) }
    return ecam.read(f, offset, width: width)
  }

  public func write(_ f: FunctionAddress, _ offset: Int, width: Int, _ value: UInt32) {
    guard f.segment == 0, let ecam = bus(f.bus) else { return }
    ecam.write(f, offset, width: width, value)
  }
}
