// SPDX-License-Identifier: BSD-3-Clause

// What devmgr hands the kernel ahead of a panic (D196): the writes that stop
// each device, which a panic with croi.panic=warmboot replays before it jumps
// into the next kernel, because a panic has no user space to ask. A set per
// PCI function (bus mastering off), registered when the function is found,
// each through a small MMIO resource devmgr makes from the one it holds, so
// the kernel writes nowhere devmgr wasn't granted.
//
// The keys: a PCI function's is its bus, device and function under a tag, so
// finding it again replaces its set and a function that goes removes it.

import PCI
import Sys

public enum PanicList {
  /// The tag in a PCI function's key:
  /// `0x1000_0000 | segment << 16 | bus << 8 | device << 3 | function`.
  public static let pciTag: UInt32 = 0x1000_0000

  public static func key(_ a: FunctionAddress) -> UInt32 {
    pciTag | UInt32(a.segment & 0xFFF) << 16 | UInt32(a.bus) << 8 | UInt32(a.device & 0x1F) << 3 | UInt32(a.function & 7)
  }

  /// The physical address of a function's command register, in the window
  /// that decodes it (`base` is bus 0's address, as ECAMWindows.Window says).
  public static func commandRegister(base: UInt64, _ a: FunctionAddress) -> UInt64 {
    base + UInt64(ECAM.offset(bus: Int(a.bus), device: a.device, function: a.function)) + UInt64(Register.command)
  }

  /// A function's set: Bus Master Enable (bit 2 of the 16-bit command register)
  /// cleared, and nothing else of the register changed.
  public static func busMasterOff(register: UInt64) -> [Power.QuiesceStep] {
    [Power.QuiesceStep(.update, width: 2, address: register, mask: UInt64(Command.busMaster), value: 0)]
  }

  /// The 4 KiB page a register is in: what devmgr's resource for it spans.
  public static func page(of address: UInt64) -> UInt64 { address & ~UInt64(4095) }

  /// What registering did.
  public struct Outcome: Equatable, Sendable {
    public var registered = 0
    public var refused = 0
    public init() {}
    public var text: String { "\(registered) registered, \(refused) refused" }
  }

  /// Registers (or with `steps` empty, removes) `key`'s set through a resource for the page of `register`,
  /// made from `root`, the MMIO ranged root devmgr holds. `power` is the power system resource. Both are
  /// borrowed.
  public static func register(power: borrowing Handle, root: borrowing Handle, key: UInt32, register: UInt64,
                              steps: [Power.QuiesceStep]) throws(Status) {
    let resource = try Resource.create(parent: root, kind: .mmio, base: page(of: register), size: 4096, name: "quiesce")
    try Power.quiesceSet(power, key: key, mmio: resource, steps: steps)
  }
}
