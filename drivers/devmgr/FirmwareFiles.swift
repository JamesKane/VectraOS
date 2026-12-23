// SPDX-License-Identifier: BSD-3-Clause

// The files of the boot image's lib/firmware/ that a driver's record names
// (`firmware PATH`, driver(6)), read only at its host's /lib/firmware: a tree of
// the device's own, so a host reads no other's. A file is a Memory of the
// image's bytes, which the host may map or read.

import DevMgr
import IPC
import Launch
import Node
import Sys

final class FirmwareFiles: @unchecked Sendable {
  let image: Bootfs?
  /// Each device's tree, made on its first start and kept for its next, with
  /// the dispatcher that serves them all.
  let kept = Locked<[(service: String, tree: NodeTree)]>([])
  let dispatcher: IPCDispatcher?

  init(_ bootfs: borrowing Handle) {
    image = try? Bootfs.map(bootfs.raw, me: Process.own)
    dispatcher = try? IPCDispatcher()
    if let dispatcher { _ = try? Thread.spawn { dispatcher.run() }.release() }
  }

  /// Mounts what `d` names in the namespace of the host of `service`; a file
  /// the image lacks is said, and left for the driver to miss.
  func give(_ service: String, _ d: DriverManifest, _ startup: Startup) {
    guard !d.firmware.isEmpty, let tree = tree(service, d) else { return }
    guard let ends = try? Channel.create(), (try? tree.serve(ends.b)) != nil else {
      Log.warning("devmgr: \(service): its firmware can't be served")
      return
    }
    startup.mount(ends.a, at: "/lib/firmware")
  }

  private func tree(_ service: String, _ d: DriverManifest) -> NodeTree? {
    if let made = kept.withLock({ list in list.first { same($0.service, service) }?.tree }) { return made }
    guard let image, let dispatcher else { return nil }
    let tree = NodeTree(dispatcher: dispatcher)
    for path in d.firmware {
      guard let file = image.find("lib/firmware/" + path), let at = unsafe UnsafeRawPointer(bitPattern: UInt(image.base + file.offset)) else {
        print("devmgr: \(service): no firmware \(path)")
        continue
      }
      unsafe tree.memory(path, at: at, size: file.length)
    }
    kept.withLock { $0.append((service, tree)) }
    return tree
  }
}
