// SPDX-License-Identifier: BSD-3-Clause

// The machine tree over Athanor (reboot(8)): `reboot` and `poweroff` end
// every service, then ask firmware through the launcher's Trap for that one
// function; `warmboot [COMMAND LINE]` starts a kernel and boot image in place
// of the running ones, the boot image's own or those written to `warm/kernel`
// and `warm/bootfs` first. A device that still writes memory would write into
// the next kernel, so a warm boot is refused unless the service that holds
// the devices has quieted them.

import Node
import Sys

/// The images a warm boot takes from the tree: lazily filled Memory mapped
/// here, and how much of each was written.
final class WarmImages: @unchecked Sendable {
  struct Image {
    var at: UInt64 = 0
    var size: UInt64 = 0
  }
  static let kernelLimit: UInt64 = 64 << 20, bootfsLimit: UInt64 = 512 << 20
  let lock = Lock()
  var kernel = Image()
  var bootfs = Image()

  /// A write of `data` at `offset`; one at 0 starts the image over.
  func receive(_ image: WritableKind, _ offset: UInt64, _ data: [UInt8]) throws(NodeError) {
    let limit = image == .kernel ? Self.kernelLimit : Self.bootfsLimit
    guard offset <= limit, UInt64(data.count) <= limit - offset else { throw .invalid }
    lock.lock()
    defer { lock.unlock() }
    var to = image == .kernel ? kernel : bootfs
    if to.at == 0 {
      guard let m = try? Memory.create(pages: limit >> 12), let at = try? Memory.map(m, length: limit, Prot.read | Prot.write) else { throw .io }
      to.at = at  // the mapping holds the memory
    }
    if offset == 0 { to.size = 0 }
    var i: UInt64 = 0
    for b in data {
      store8(to.at + offset + i, UInt64(b))
      i += 1
    }
    to.size = max(to.size, offset + UInt64(data.count))
    if image == .kernel { kernel = to } else { bootfs = to }
  }

  enum WritableKind { case kernel, bootfs }

  /// What was written, once: the next warm boot starts empty.
  func take() -> (kernel: Image, bootfs: Image) {
    lock.withLock {
      let taken = (kernel: kernel, bootfs: bootfs)
      kernel.size = 0
      bootfs.size = 0
      return taken
    }
  }
}

/// What restarts and powers off the machine: firmware, asked through a Trap.
final class PowerSwitch {
  let launcher: Launcher
  let trapped: UInt64

  static func present(_ launcher: Launcher) -> Bool { launcher.backing.traps != nil }

  /// Refused where the kernel made no Trap for it.
  init(_ launcher: Launcher, _ command: String) throws(LaunchError) {
    self.launcher = launcher
    do throws(Status) { trapped = try launcher.backing.trap(NodeIPC.same(command, "poweroff") ? Traps.off : Traps.reset) } catch {
      throw LaunchError("no trap (status \(error.rawValue))")
    }
  }

  /// Ends every service, then asks. Returns only if firmware refused. The
  /// one that holds the hardware runs on: whether it quieted every device or
  /// not, their memory is theirs until the machine is down.
  func fire(_ command: String) throws(LaunchError) {
    let off = NodeIPC.same(command, "poweroff")
    note(off ? "powering off" : "rebooting")
    launcher.killAll(sparingRoot: true)
    let r = sys(Call.lease, 13, trapped, off ? 2 : 1)
    throw LaunchError("firmware refused (status \(r.status))")
  }
}

extension Launcher {
  /// `warm/kernel` and `warm/bootfs`, written before a `warmboot`.
  func machineNodes(_ tree: NodeTree) -> [TreeNode] {
    let images = backing.uploads
    let dir = tree.directory("warm")
    return [
      tree.device("warm/kernel", size: { images.lock.withLock { images.kernel.size } }, read: { (_, _) throws(NodeError) in [] },
                  write: { (offset, data) throws(NodeError) in try images.receive(.kernel, offset, data) }),
      tree.device("warm/bootfs", size: { images.lock.withLock { images.bootfs.size } }, read: { (_, _) throws(NodeError) in [] },
                  write: { (offset, data) throws(NodeError) in try images.receive(.bootfs, offset, data) }),
      dir,
    ]
  }

  /// `warmboot [COMMAND LINE]`, its words joined by single spaces.
  func machineCommand(_ words: [String]) -> (@Sendable () -> Void)? {
    guard `is`(words[0], "warmboot") else { return nil }
    var line: [UInt8] = []
    var w = 1
    while w < words.count {
      if w > 1 { line.append(0x20) }
      line.append(contentsOf: Array(words[w].utf8))
      w += 1
    }
    let cmdline = line
    return { [self] in
      do throws(LaunchError) { try warmBoot(cmdline) } catch { log?("warmboot: \(error.description)") }
    }
  }

  /// The kernel checks the images before it stops anything; a start that
  /// works does not return.
  func warmBoot(_ cmdline: [UInt8]) throws(LaunchError) {
    guard cmdline.count <= 3000 else { throw LaunchError("command line too long") }
    let trapped: UInt64
    do throws(Status) { trapped = try backing.trap(Traps.warm) } catch { throw LaunchError("no trap (status \(error.rawValue))") }
    let given = backing.uploads.take()
    let bootfs = backing.bootfs
    let own = bootfs.find("athanor/kernel.elf")
    let copied = given.kernel.size == 0
    let kernelLength = copied ? (own?.length ?? 0) : given.kernel.size
    guard kernelLength > 0 else { throw LaunchError("no athanor/kernel.elf in the boot image") }
    // A page of the request, one of the command line, and the boot image's kernel, which must start on a page.
    let length = (2 + (copied ? (kernelLength + 4095) >> 12 : 0)) << 12
    guard let staging = try? Memory.create(pages: length >> 12), let at = try? Memory.map(staging, length: length, Prot.read | Prot.write)
    else { throw LaunchError("no memory") }
    var kernelAt = given.kernel.at
    if copied, let own {
      kernelAt = at + 8192
      var i: UInt64 = 0
      while i < own.length {
        store8(kernelAt + i, load8(bootfs.base + own.offset + i))
        i += 1
      }
    }
    let cmdAt = at + 4096
    var i: UInt64 = 0
    for b in cmdline {
      store8(cmdAt + i, UInt64(b))
      i += 1
    }
    store64(at, kernelAt)
    store64(at + 8, kernelLength)
    store64(at + 16, given.bootfs.size > 0 ? given.bootfs.at : bootfs.base)
    store64(at + 24, given.bootfs.size > 0 ? given.bootfs.size : bootfs.size)
    store64(at + 32, cmdAt)
    store64(at + 40, UInt64(cmdline.count))
    note("warm boot")
    let holder = locked { () -> (name: String, running: Bool)? in
      for s in services where s.place.hadRoot { return (s.manifest.service, s.instance != nil) }
      return nil
    }
    let untaken = announceShutdown()
    if let holder, !holder.running || untaken.contains(where: { NodeIPC.same($0, holder.name) }) {
      throw LaunchError("\(holder.name) hasn't quieted the devices: they may still write memory; reboot instead")
    }
    killAll()
    let r = sys(Call.lease, 13, trapped, 3, at)
    throw LaunchError("refused (status \(r.status))")
  }
}
