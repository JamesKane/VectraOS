// SPDX-License-Identifier: BSD-3-Clause

// The buses PCI host drivers bring up (D154, DriverHost's HostedBus): a
// host serves `pci` once its link is up, and devmgr binds the functions
// it lists as it binds ECAM's. Each function's configuration space is a
// page the host fixed, mapped here uncached as ECAM's buses are; the
// host's memory windows are its root bridge's.

import CroiMMIO
import DeviceTreeBus
import DriverHost
import PCI
import Sys

/// The listed functions' pages, each mapped the first time it is touched
/// under devmgr's MMIO ranged root (which stays its owner's). A function
/// not listed, or a page that can't be mapped, reads as all ones.
public final class HostedConfig: ConfigSpace, @unchecked Sendable {
  final class Page {
    let address: FunctionAddress
    let mapping: Mapping
    init(_ address: FunctionAddress, _ mapping: consuming Mapping) {
      self.address = address
      self.mapping = mapping
    }
    var base: UInt64 { unsafe UInt64(UInt(bitPattern: mapping.address)) }
  }

  let root: UInt32
  public let bus: HostedBus
  let lock = Lock()
  var pages: [Page] = []
  var refused: [FunctionAddress] = []

  public init(mmioRoot: UInt32, bus: HostedBus) {
    root = mmioRoot
    self.bus = bus
  }

  /// The listed functions' addresses, in the host's segment.
  public var addresses: [FunctionAddress] {
    bus.functions.map { FunctionAddress(segment: bus.segment, bus: $0.bus, device: $0.device, function: $0.function) }
  }

  /// The physical address of `f`'s page.
  public func page(_ f: FunctionAddress) -> UInt64? {
    guard f.segment == bus.segment else { return nil }
    return bus.functions.first { $0.bus == f.bus && $0.device == f.device && $0.function == f.function }?.page
  }

  /// The host's root bridge: its buses and memory windows, at the CPU's
  /// own addresses.
  public var bridge: RootBridge {
    RootBridge(firstBus: 0, lastBus: 255, windows: bus.memory.map {
      RootBridge.Window(minimum: $0.minimum, maximum: $0.maximum, translation: 0)
    })
  }

  func mapped(_ f: FunctionAddress) -> UInt64? {
    guard let physical = page(f) else { return nil }
    return lock.withLock { () -> UInt64? in
      if let p = pages.first(where: { $0.address == f }) { return p.base }
      if refused.contains(f) { return nil }
      do throws(Status) {
        let parent = Handle(raw: root)  // the caller's
        let resource: Handle
        do throws(Status) {
          resource = try Sys.Resource.create(parent: parent, kind: .mmio, base: physical, size: 4096, name: "config")
        } catch {
          _ = parent.release()
          throw error
        }
        _ = parent.release()
        let vmo = try VMO.physical(resource: resource, address: physical, size: 4096)
        try VMO.setCachePolicy(vmo, .uncachedDevice)
        let p = Page(f, try VMO.map(vmo, length: 4096))
        pages.append(p)
        return p.base
      } catch {
        refused.append(f)
        return nil
      }
    }
  }

  public func read(_ f: FunctionAddress, _ offset: Int, width: Int) -> UInt32 {
    guard offset >= 0, offset + width <= 4096, offset % max(width, 1) == 0, let base = mapped(f) else {
      return UInt32.max >> (32 - 8 * min(max(width, 1), 4))
    }
    let at = base + UInt64(offset)
    switch width {
    case 1: return UInt32(croi_mmio_read8(at))
    case 2: return UInt32(croi_mmio_read16(at))
    default: return croi_mmio_read32(at)
    }
  }

  public func write(_ f: FunctionAddress, _ offset: Int, width: Int, _ value: UInt32) {
    guard offset >= 0, offset + width <= 4096, offset % max(width, 1) == 0, let base = mapped(f) else { return }
    let at = base + UInt64(offset)
    switch width {
    case 1: croi_mmio_write8(at, UInt8(truncatingIfNeeded: value))
    case 2: croi_mmio_write16(at, UInt16(truncatingIfNeeded: value))
    default: croi_mmio_write32(at, value)
    }
  }
}

/// What a host's node has, to check its `pci` against: its `reg` ranges, its
/// interrupts and, where it has `ranges`, the windows they pass through.
public struct HostNodeClaims: Sendable {
  var reg: [(base: UInt64, size: UInt64)] = []
  var interrupts: [UInt32] = []
  /// The memory windows of its `ranges` that map bus addresses to the CPU's own.
  var windows: [(minimum: UInt64, maximum: UInt64)] = []

  public init(reg: [(base: UInt64, size: UInt64)], interrupts: [UInt32], properties: String) {
    self.reg = reg
    self.interrupts = interrupts
    windows = HostNodeClaims.identity(properties)
  }

  public init(node: TreeDevice) {
    self.init(reg: node.ranges.map { ($0.base, $0.size) }, interrupts: node.interrupts.map { $0.gsi },
              properties: node.properties)
  }

  /// The `ranges` line's memory windows (space 2 or 3 in the first cell's
  /// bits 24-25) whose PCI and CPU addresses are the same: seven cells each,
  /// three of PCI address, two of the CPU's and two of size.
  static func identity(_ properties: String) -> [(minimum: UInt64, maximum: UInt64)] {
    var out: [(minimum: UInt64, maximum: UInt64)] = []
    var cells: [UInt64] = []
    var word: [UInt8] = []
    var line: [[UInt8]] = []
    func endWord() {
      if !word.isEmpty { line.append(word) }
      word = []
    }
    func endLine() {
      endWord()
      let words = line
      line = []
      guard let first = words.first, first.elementsEqual("ranges".utf8), cells.isEmpty else { return }
      for w in words.dropFirst() {
        if let v = cell(w) { cells.append(v) }
      }
    }
    for c in properties.utf8 {
      if c == 0x0A { endLine() } else if c == 0x20 || c == UInt8(ascii: "<") || c == UInt8(ascii: ">") { endWord() } else { word.append(c) }
    }
    endLine()
    var i = 0
    while i + 7 <= cells.count {
      let space = cells[i] >> 24 & 3
      let pci = cells[i + 1] << 32 | cells[i + 2], cpu = cells[i + 3] << 32 | cells[i + 4]
      let size = cells[i + 5] << 32 | cells[i + 6]
      if space >= 2, pci == cpu, size > 0 { out.append((pci, pci &+ (size - 1))) }
      i += 7
    }
    return out
  }

  static func cell(_ w: [UInt8]) -> UInt64? {
    let hex = w.count > 2 && w[0] == UInt8(ascii: "0") && w[1] == UInt8(ascii: "x")
    var v: UInt64 = 0
    var i = hex ? 2 : 0
    while i < w.count {
      let c = w[i]
      let digit: UInt64
      switch c {
      case 0x30...0x39: digit = UInt64(c - 0x30)
      case 0x61...0x66 where hex: digit = UInt64(c - 0x61 + 10)
      case 0x41...0x46 where hex: digit = UInt64(c - 0x41 + 10)
      default: return nil
      }
      v = v &* (hex ? 16 : 10) &+ digit
      i += 1
    }
    return v
  }

  func inReg(_ base: UInt64, _ size: UInt64) -> Bool {
    reg.contains { r in base >= r.base && size <= r.size && base - r.base <= r.size - size }
  }

  /// What `bus` names that the host doesn't have, or nil.
  public func refusal(of bus: HostedBus) -> String? {
    for f in bus.functions where !inReg(f.page, 4096) { return "function page " + Pages.hex(f.page) + " is not in its reg" }
    for m in bus.memory where !windows.contains(where: { m.minimum >= $0.minimum && m.maximum <= $0.maximum }) {
      return "memory window " + Pages.hex(m.minimum) + " is not in its ranges"
    }
    if let msi = bus.msi {
      if !inReg(msi.registers, 16) { return "MSI registers " + Pages.hex(msi.registers) + " are not in its reg" }
      if !interrupts.contains(msi.gsi) { return "interrupt \(msi.gsi) is not its own" }
    }
    return nil
  }
}
