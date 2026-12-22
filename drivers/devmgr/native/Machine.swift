// SPDX-License-Identifier: BSD-3-Clause

// The machine under devmgr over Athanor: physical memory, I/O ports and PCI
// configuration space, each through the root lease devmgr holds. ../host is
// the other half, for the host's tests; what each declares is reached by the
// same names.

import CroiMMIO
import DevMgrPCI
import PCI
import Sys

/// How an interrupt a device's _CRS or _PRT names is signalled.
public enum Interrupt {
  public enum Mode: UInt32, Equatable, Sendable { case edgeHigh = 0, edgeLow = 1, levelHigh = 2, levelLow = 3 }
}

/// Physical memory through windows of the root lease, each mapped as first
/// touched (Device memory) and kept for the process's life. The kernel makes
/// no window on memory it hands out, so AML can't reach a program's.
public final class PhysicalMemory: @unchecked Sendable {
  struct Range {
    let base: UInt64
    let size: UInt64
    let at: UInt64
  }

  let root: UInt64
  let lock = Lock()
  var ranges: [Range] = []
  /// Pages the kernel refused, not asked again.
  var refused: [UInt64] = []

  /// `root` stays its owner's.
  public init(root: UInt64) { self.root = root }

  public var mappedPages: Int { lock.withLock { ranges.reduce(0) { $0 + Int($1.size >> 12) } } }

  /// Where [address, address + count) is mapped here, in one range of pages.
  func place(_ address: UInt64, _ count: UInt64) -> UInt64? {
    guard count > 0, address <= UInt64.max - count - 4095 else { return nil }
    return lock.withLock { () -> UInt64? in
      for r in ranges where address >= r.base && address + count <= r.base + r.size { return r.at + (address - r.base) }
      let base = address & ~4095
      if refused.contains(base) { return nil }
      let size = ((address + count + 4095) & ~4095) - base
      guard let at = try? map(base, size) else {
        refused.append(base)
        return nil
      }
      ranges.append(Range(base: base, size: size, at: at))
      return at + (address - base)
    }
  }

  func map(_ base: UInt64, _ size: UInt64) throws(Status) -> UInt64 {
    let made = sys(Call.lease, 1, root, base, size)
    try made.check()
    let window = Handle(raw: made.r1)
    return try Windows.map(window, length: size)  // the mapping stays when the handle closes
  }

  /// `count` bytes from `address` (firmware tables), or nil if any page is refused.
  public func bytes(_ address: UInt64, _ count: Int) -> [UInt8]? {
    guard count > 0, let at = place(address, UInt64(count)) else { return nil }
    var out: [UInt8] = []
    out.reserveCapacity(count)
    for i in 0..<count { out.append(croi_mmio_read8(at + UInt64(i))) }
    return out
  }

  /// A read of 1, 2, 4 or 8 bytes; one not aligned to its width is read a
  /// byte at a time, since Device memory faults on it.
  public func read(_ address: UInt64, width: Int) -> UInt64? {
    guard let at = place(address, UInt64(max(width, 1))) else { return nil }
    if width > 1, address % UInt64(width) != 0 {
      var v: UInt64 = 0
      for i in 0..<width { v |= UInt64(croi_mmio_read8(at + UInt64(i))) << (8 * UInt64(i)) }
      return v
    }
    switch width {
    case 1: return UInt64(croi_mmio_read8(at))
    case 2: return UInt64(croi_mmio_read16(at))
    case 4: return UInt64(croi_mmio_read32(at))
    case 8: return croi_mmio_read64(at)
    default: return nil
    }
  }

  public func write(_ address: UInt64, width: Int, _ value: UInt64) -> Bool {
    guard let at = place(address, UInt64(max(width, 1))) else { return false }
    if width > 1, address % UInt64(width) != 0 {
      for i in 0..<width { croi_mmio_write8(at + UInt64(i), UInt8(truncatingIfNeeded: value >> (8 * UInt64(i)))) }
      return true
    }
    switch width {
    case 1: croi_mmio_write8(at, UInt8(truncatingIfNeeded: value))
    case 2: croi_mmio_write16(at, UInt16(truncatingIfNeeded: value))
    case 4: croi_mmio_write32(at, UInt32(truncatingIfNeeded: value))
    case 8: croi_mmio_write64(at, value)
    default: return false
    }
    return true
  }
}

/// I/O ports (amd64), asked of the root lease as AML first touches them. One
/// the kernel keeps (its console's UART) is refused, and an access there
/// fails as an unhandled region does. arm64 has none.
public final class PortSpace: @unchecked Sendable {
  let root: UInt64
  let lock = Lock()
  var granted: [(base: UInt16, count: UInt16)] = []

  public init?(root: UInt64) {
    #if arch(x86_64)
    self.root = root
    #else
    return nil
    #endif
  }

  func open(_ port: UInt16, _ width: Int) -> Bool {
    lock.withLock { () -> Bool in
      if granted.contains(where: { port >= $0.base && Int(port) + width <= Int($0.base) + Int($0.count) }) { return true }
      let lease = Handle(raw: root)  // borrowed
      let given = (try? Lease.ports(lease, domain: Process.own, base: UInt64(port), count: UInt64(width))) != nil
      _ = lease.release()
      if given { granted.append((port, UInt16(width))) }
      return given
    }
  }

  public func read(_ port: UInt16, width: Int) -> UInt32? {
    guard open(port, width) else { return nil }
    #if arch(x86_64)
    switch width {
    case 1: return UInt32(ioRead8(UInt64(port)))
    case 2: return UInt32(ioRead16(UInt64(port)))
    case 4: return ioRead32(UInt64(port))
    default: return nil
    }
    #else
    return nil
    #endif
  }

  public func write(_ port: UInt16, width: Int, _ value: UInt32) -> Bool {
    guard open(port, width) else { return false }
    #if arch(x86_64)
    switch width {
    case 1: ioWrite8(UInt64(port), UInt8(truncatingIfNeeded: value))
    case 2: ioWrite16(UInt64(port), UInt16(truncatingIfNeeded: value))
    case 4: ioWrite32(UInt64(port), value)
    default: return false
    }
    return true
    #else
    return false
    #endif
  }
}

/// Configuration space of the functions the bus manager's walk found
/// (pci/Ecam.swift), and of no other: a read outside what the MCFG's
/// allocations decode may never complete, so one of a function that isn't
/// there reads as all ones without touching the bus.
public final class BusConfig: ConfigSpace, @unchecked Sendable {
  public let functions: [PCIFunction]
  public init(_ bus: PCIBus?) { functions = bus?.functions ?? [] }

  public static func address(_ f: PCIFunction) -> FunctionAddress {
    FunctionAddress(segment: UInt16(f.segment), bus: UInt8(f.bus), device: UInt8(f.slot), function: UInt8(f.function))
  }

  func find(_ a: FunctionAddress) -> PCIFunction? {
    for f in functions where f.segment == UInt64(a.segment) && f.bus == UInt64(a.bus) && f.slot == UInt64(a.device)
      && f.function == UInt64(a.function) { return f }
    return nil
  }

  public func read(_ f: FunctionAddress, _ offset: Int, width: Int) -> UInt32 {
    guard offset >= 0, width > 0, offset + width <= 4096, offset % width == 0, let at = find(f) else {
      return UInt32.max >> UInt32(32 - 8 * min(max(width, 1), 4))
    }
    return UInt32(truncatingIfNeeded: at.read(offset, width: width))
  }

  public func write(_ f: FunctionAddress, _ offset: Int, width: Int, _ value: UInt32) {
    guard offset >= 0, width > 0, offset + width <= 4096, offset % width == 0, let at = find(f) else { return }
    at.write(offset, width: width, UInt64(value))
  }
}

extension BusConfig {
  /// `f` as devices are matched: its ids and class, with no write to it (its
  /// BARs are sized when it is granted, not before).
  public static func identity(_ f: PCIFunction) -> Function {
    func r(_ offset: Int, _ width: Int) -> UInt64 { f.read(offset, width: width) }
    let device = f.header == 0
    return Function(
      address: address(f), vendor: f.vendor, device: f.device, classCode: UInt8(truncatingIfNeeded: f.classCode >> 16),
      subclass: UInt8(truncatingIfNeeded: f.classCode >> 8), progIF: UInt8(truncatingIfNeeded: f.classCode),
      revision: UInt8(truncatingIfNeeded: r(Register.revision, 1)), headerType: UInt8(truncatingIfNeeded: f.header),
      subsystemVendor: device ? UInt16(truncatingIfNeeded: r(Register.subsystemVendor, 2)) : 0,
      subsystem: device ? UInt16(truncatingIfNeeded: r(Register.subsystem, 2)) : 0,
      interruptPin: f.header <= 1 ? UInt8(truncatingIfNeeded: r(Register.interruptPin, 1)) : 0, bars: [], capabilities: [],
      secondaryBus: f.header == 1 ? UInt8(truncatingIfNeeded: r(Register.secondaryBus, 1)) : nil)
  }
}
