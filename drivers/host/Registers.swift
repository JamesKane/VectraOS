// SPDX-License-Identifier: BSD-3-Clause

// A device's registers, mapped uncached (DeviceResources.map), read and
// written through the runtime's accessors (croi/mmio.h, D74).

import CroiMMIO
import Sys

/// A device's registers, mapped: loads and stores are volatile, each made
/// once and in order, at offsets from the window's start.
@safe public struct Registers: ~Copyable {
  let mapping: Mapping
  let offset: Int
  public let size: Int
  /// The physical address of its first register.
  public let physical: UInt64

  init(_ mapping: consuming Mapping, offset: Int, size: Int, physical: UInt64 = 0) {
    self.mapping = mapping
    self.offset = offset
    self.size = size
    self.physical = physical
  }

  func at<T>(_ o: Int, _: T.Type) -> UInt64 {
    precondition(o >= 0 && o + MemoryLayout<T>.size <= size && o % MemoryLayout<T>.size == 0)
    return unsafe UInt64(UInt(bitPattern: mapping.address)) + UInt64(offset + o)
  }

  /// The window an MMIO resource covers, mapped uncached: a device's BAR,
  /// or registers a service was granted (power(8)'s CPPC registers).
  /// `extent`, if more than the resource's size, is how far from its base
  /// the registers reach within the pages mapped (a devicetree `reg` that
  /// says less than the block has: the K1's GPIO banks).
  public static func map(_ resource: borrowing Handle, extent: Int = 0) throws(Status) -> Registers {
    let info = try Resource.info(resource)
    guard info.kind == ResourceKind.mmio.rawValue else { throw .wrongType }
    let base = info.base & ~4095
    let size = Int((info.base - base + info.size + 4095) & ~4095)
    let vmo = try VMO.physical(resource: resource, address: base, size: size)
    let reach = max(Int(info.size), extent)
    guard Int(info.base - base) + reach <= size else { throw .outOfRange }
    return Registers(try VMO.map(vmo, length: size), offset: Int(info.base - base), size: reach, physical: info.base)
  }

  /// The window a physical VMO covers, which devmgr made over the range
  /// [`base`, `base` + `size`) (DeviceHandle.windowName), mapped; `extent`
  /// as for a resource's.
  public static func map(window vmo: borrowing Handle, base: UInt64, size: UInt64, extent: Int = 0) throws(Status)
    -> Registers
  {
    let aligned = base & ~4095
    let length = Int((base - aligned + size + 4095) & ~4095)
    let reach = max(Int(size), extent)
    guard Int(base - aligned) + reach <= length else { throw .outOfRange }
    return Registers(try VMO.map(vmo, length: length), offset: Int(base - aligned), size: reach, physical: base)
  }

  public func load64(_ o: Int) -> UInt64 { croi_mmio_read64(at(o, UInt64.self)) }
  public func load32(_ o: Int) -> UInt32 { croi_mmio_read32(at(o, UInt32.self)) }
  public func load16(_ o: Int) -> UInt16 { croi_mmio_read16(at(o, UInt16.self)) }
  public func load8(_ o: Int) -> UInt8 { croi_mmio_read8(at(o, UInt8.self)) }
  public func store64(_ o: Int, _ v: UInt64) { croi_mmio_write64(at(o, UInt64.self), v) }
  public func store32(_ o: Int, _ v: UInt32) { croi_mmio_write32(at(o, UInt32.self), v) }
  public func store16(_ o: Int, _ v: UInt16) { croi_mmio_write16(at(o, UInt16.self), v) }
  public func store8(_ o: Int, _ v: UInt8) { croi_mmio_write8(at(o, UInt8.self), v) }
}

/// A device's registers as a driver that is also checked over a model of
/// its device takes them: the mapped window (`MappedRegisters`), or the
/// model.
public protocol RegisterFile: AnyObject {
  func load8(_ o: Int) -> UInt8
  func load16(_ o: Int) -> UInt16
  func load32(_ o: Int) -> UInt32
  func load64(_ o: Int) -> UInt64
  func store8(_ o: Int, _ v: UInt8)
  func store16(_ o: Int, _ v: UInt16)
  func store32(_ o: Int, _ v: UInt32)
  func store64(_ o: Int, _ v: UInt64)
}

/// A mapped window as a `RegisterFile`.
public final class MappedRegisters: RegisterFile {
  let regs: Registers
  public init(_ regs: consuming Registers) { self.regs = regs }
  public func load8(_ o: Int) -> UInt8 { regs.load8(o) }
  public func load16(_ o: Int) -> UInt16 { regs.load16(o) }
  public func load32(_ o: Int) -> UInt32 { regs.load32(o) }
  public func load64(_ o: Int) -> UInt64 { regs.load64(o) }
  public func store8(_ o: Int, _ v: UInt8) { regs.store8(o, v) }
  public func store16(_ o: Int, _ v: UInt16) { regs.store16(o, v) }
  public func store32(_ o: Int, _ v: UInt32) { regs.store32(o, v) }
  public func store64(_ o: Int, _ v: UInt64) { regs.store64(o, v) }
}
