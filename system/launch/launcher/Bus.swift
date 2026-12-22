// SPDX-License-Identifier: BSD-3-Clause

// The launcher as the hardware's holder: its DeviceBroker over the bus
// manager (drivers/devmgr/pci), which has the root lease.

import DevMgrPCI
import Launch
import Sys

final class BusBroker: DeviceBroker, @unchecked Sendable {
  let bus: BusManager
  /// What is handed out, by the number given for it.
  var out: [(id: UInt64, grant: DeviceGrant)] = []
  var last: UInt64 = 0

  init(root: consuming Handle) {
    bus = BusManager(root: root)
    super.init()
  }

  override func understands(_ word: String) -> Bool { DeviceMatch.parse(word) != nil }

  override func grant(_ matches: [String], framebuffer: Bool, to domain: borrowing Handle,
                      into block: inout StartupBuilder) throws(Status) -> DeviceGranted {
    var parsed: [DeviceMatch] = []
    for w in matches {
      guard let m = DeviceMatch.parse(w) else { throw .invalid }
      parsed.append(m)
    }
    let g = try bus.grant(parsed, framebuffer: framebuffer, to: domain.raw, into: &block)
    last += 1
    out.append((last, g))
    return DeviceGranted(id: last, functions: g.functions.count, framebuffer: g.framebuffer)
  }

  override func end(_ granted: DeviceGranted) -> Bool {
    guard let i = out.firstIndex(where: { $0.id == granted.id }) else { return true }
    return bus.end(out.remove(at: i).grant)
  }

  /// Bus mastering off; a bridge's stays, for what the next boot starts.
  override func quiesce() {
    guard let pci = bus.pci else { return }
    for f in pci.functions where f.header == 0 { f.write(4, width: 2, f.read(4, width: 2) & ~4) }
  }
}
