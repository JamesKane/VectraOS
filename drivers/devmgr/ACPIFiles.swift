// SPDX-License-Identifier: BSD-3-Clause

// A platform driver's /dev/acpi: what the firmware's tables say of its own
// device, and of no other's. `power` alone, read only: whether the device's
// power resources are on, evaluated at each read, so that a driver of a device
// the firmware may have left dark can tell before it reads a register.

import DevMgr
import IPC
import Launch
import Node
import Sys

final class ACPIFiles: @unchecked Sendable {
  let acpi: ACPIState?
  /// Each device's tree, made on its first start and kept for its next.
  let kept = Locked<[(service: String, tree: NodeTree)]>([])
  /// Its own: a method may sleep, which must keep no other tree waiting.
  let dispatcher: IPCDispatcher?

  init(_ acpi: ACPIState?) {
    self.acpi = acpi
    dispatcher = try? IPCDispatcher()
    if let dispatcher { _ = try? Thread.spawn { dispatcher.run() }.release() }
  }

  /// Mounts the device at `path`'s in the namespace of the host of `service`.
  func give(_ service: String, _ path: String, _ startup: Startup) {
    guard let acpi, let dispatcher else { return }
    let tree = kept.withLock { list -> NodeTree in
      if let made = list.first(where: { same($0.service, service) })?.tree { return made }
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("power", read: { acpi.powerState(path) + "\n" })
      list.append((service, tree))
      return tree
    }
    guard let ends = try? Channel.create(), (try? tree.serve(ends.b)) != nil else {
      Log.warning("devmgr: \(service): its /dev/acpi can't be served")
      return
    }
    startup.mount(ends.a, at: "/dev/acpi")
  }
}
