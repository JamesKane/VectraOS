// SPDX-License-Identifier: BSD-3-Clause

// Mapping a device's registers on Croi: from an MMIO resource, or the
// physical VMO devmgr made over a window.

import Sys

extension Registers {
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
}
