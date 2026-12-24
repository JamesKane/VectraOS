// SPDX-License-Identifier: BSD-3-Clause

// A platform driver's /dev/acpi: what the firmware's tables say of its own
// device, and of no other's, read only. `power`: whether the device's power
// resources are on, evaluated at each read, so that a driver of a device the
// firmware may have left dark can tell before it reads a register. `clocks`:
// its CLKT's, by the SCMI agent's ids. `links`: what its tables link it to,
// each provider by its host's service. A display engine's transmitter is in
// its engine's power domain, so its driver reads the engine's, at /dev/engine.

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

  /// Mounts the device `d`'s, whose host is `service`, at `at` in a host's namespace; `provider` gives the service of the host a link
  /// names by path.
  func give(_ service: String, _ d: Device.ACPIDevice, _ startup: Startup, at: String = "/dev/acpi", provider: @escaping @Sendable (String) -> String?) {
    guard let acpi, let dispatcher else { return }
    let tree = kept.withLock { list -> NodeTree in
      if let made = list.first(where: { same($0.service, service) })?.tree { return made }
      let tree = NodeTree(dispatcher: dispatcher)
      let path = d.path, links = d.links
      tree.text("power", read: { acpi.powerState(path) + "\n" })
      tree.text("clocks", read: { Links.clocks(links) })
      tree.text("links", read: { Links.text(links, service: provider) })
      list.append((service, tree))
      return tree
    }
    guard let ends = try? Channel.create(), (try? tree.serve(ends.b)) != nil else {
      Log.warning("devmgr: \(service): its \(at) can't be served")
      return
    }
    startup.mount(ends.a, at: at)
  }
}
