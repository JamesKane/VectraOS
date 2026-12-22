// SPDX-License-Identifier: BSD-3-Clause

// The launcher's hardware: the root lease userboot started it with, which it
// gives away whole, once, to the first service whose manifest says `resource
// mmio` (devmgr). It never touches a device itself, and with the lease gone
// neither it nor another service can take it again: only a program with the
// hardware authority gets one from the kernel, and this one has none to pass on.

import DevMgrPCI
import Launch
import Sys

final class RootBroker: DeviceBroker, @unchecked Sendable {
  /// The lease's raw handle, 0 once given; one thread at a time asks.
  var lease: UInt64
  let rsdp: UInt64

  init(_ root: consuming RootLease) {
    rsdp = root.rsdp
    lease = root.handle.release()
    super.init()
  }

  override var hasRoot: Bool { lease != 0 }

  override func grant(_ service: String, root: Bool, to domain: borrowing Handle,
                      into block: inout StartupBuilder) throws(Status) -> DeviceGranted? {
    guard root else { return nil }
    guard lease != 0 else { throw .revoked }
    let given = RootLease(handle: Handle(raw: lease), rsdp: rsdp)
    lease = 0
    try given.give(to: domain.raw, into: &block)
    return nil
  }

  /// No service asked for it, so none will.
  func close() {
    if lease != 0 { _ = Handle(raw: lease) }
    lease = 0
  }
}
