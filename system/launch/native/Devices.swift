// SPDX-License-Identifier: BSD-3-Clause

// How a launcher hands hardware to what it starts: through a DeviceBroker,
// asked as each program is about to run and told as it ends. The system's
// launcher has one that gives the root lease away once, to the service whose
// manifest asks for it (launcher/Root.swift: devmgr), and devmgr's own
// launcher one that gives each driver host its device (drivers/devmgr). The
// launcher keeps none of the hardware, only the Traps below.

import Sys

/// What one instance was handed.
public struct DeviceGranted: Sendable {
  /// The broker's number for it.
  public var id: UInt64
  public init(id: UInt64) { self.id = id }
}

/// A class to subclass, not a protocol: an existential's extension methods
/// trap in Embedded Swift 6.4. The launcher calls it from one thread at a time.
open class DeviceBroker: @unchecked Sendable {
  public init() {}

  /// Whether a manifest's `resource mmio` can be granted.
  open var hasRoot: Bool { false }

  /// Hands the program in `domain`, not yet started, what is `service`'s, by
  /// handles and names added to its startup `block`; `root`, whether its
  /// manifest asks for the root lease. Nil where there is nothing for it.
  open func grant(_ service: String, root: Bool, to domain: borrowing Handle,
                  into block: inout StartupBuilder) throws(Status) -> DeviceGranted? { nil }

  /// The program has ended, or is ending: its devices are quiet and every
  /// window, line and stream of theirs is gone. Whether they all are.
  open func end(_ granted: DeviceGranted) -> Bool { true }
}

/// The firmware and kernel functions the launcher asks for: a restart, a
/// power off, a warm boot, the sampler and the clock's setting, a Trap for each, good for that
/// function alone. Made by the launcher itself from the root lease before it
/// gives the lease away, since the kernel ends a Trap with the domain that
/// made it: so they work when devmgr has died.
public final class Traps: @unchecked Sendable {
  public static let reset: UInt64 = 2, off: UInt64 = 4, warm: UInt64 = 8, sampler: UInt64 = 16, clock: UInt64 = 32
  var held: [(mask: UInt64, raw: UInt64)] = []

  public init(root: UInt64) {
    for mask in [Self.reset, Self.off, Self.warm, Self.sampler, Self.clock] {
      let made = sys(Call.lease, 12, root, mask)
      if made.status == 0 { held.append((mask, made.r1)) }
    }
  }

  public var count: Int { held.count }

  /// The Trap for `mask`, which stays this one's.
  func raw(_ mask: UInt64) throws(Status) -> UInt64 {
    for h in held where h.mask == mask { return h.raw }
    throw .unsupported
  }
}
