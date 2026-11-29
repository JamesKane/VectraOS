// SPDX-License-Identifier: BSD-3-Clause

// bin/kbdfs (D83): the keyboard and the console, after 9front's kbdfs(8).
// Keyboard drivers push HID usages to `kbin`; its tree, which manifests
// mount before /dev, serves:
//   kbd       `k` and `K` with the keys held, `c` with what was typed (a read waits, D84)
//   cons      what was typed, cooked into lines or raw; writes go to the console
//   consctl   `rawon`, `rawoff` (raw lasts while it is open)
//   kbmap     the keymap by usage, `layer usage rune` lines
//   layout    the layout's name; a write of one of `layouts` loads its keymap
//   kbin      usages pushed by drivers: a usage, then 1 pressed or 0 released
//   kbdin     `k`, `K`, `c`, `r` and `R` messages typed for someone else
// Everything runs on its dispatcher's thread, the Keyboard's state with it.
//
// What's written to cons, and cooking's echo, go to the console's `write`,
// mounted at /mnt/console (the debuglog where there's none). Kdel typed
// to a cooked cons posts `interrupt` to kbdfs's own note group through
// /proc, as 9front's intrproc does: manifests put the console's shell in
// it (`notegroup kbdfs`). kbdfs takes its notes and ignores interrupts.

import IPC
import Kbdfs
import Node
import Sys

/// The console's `write`, opened again after a failure (a restart); the
/// debuglog while there's none.
final class Screen: @unchecked Sendable {
  let namespace: Namespace?
  let lock = Lock()
  var write: NodeIPC.NodeClient?
  init(_ namespace: Namespace?) { self.namespace = namespace }

  func show(_ bytes: [UInt8]) {
    let shown = lock.withLock { () -> Bool in
      for _ in 0..<2 {
        if write == nil { write = try? namespace?.open("/mnt/console/write") }
        if (try? write?.write(offset: 0, bytes)) != nil { return true }
        write = nil
      }
      return false
    }
    if !shown { print(String(decoding: bytes, as: UTF8.self), terminator: "") }
  }
}

@main struct KbdfsService {
  static func main() {
    let start = Startup.current
    let namespace = try? Namespace(start)
    let screen = Screen(namespace)
    let dispatcher: IPCDispatcher
    do throws(Status) { dispatcher = try IPCDispatcher() } catch { Process.fail("can't make a dispatcher") }
    let tree = NodeTree(dispatcher: dispatcher)
    // Its note group's /proc/N/notepg: N its own pid.
    let notepg = ((try? Process.current().info().koid)?.description).map { "/proc/\($0)/notepg" }
    try? Note.notify { $0.utf8.elementsEqual("interrupt".utf8) }  // bytes: tier 0 has no Unicode tables
    let keyboard = Keyboard(echo: { screen.show($0) }, interrupt: {
      // Off the dispatcher's thread: proc posts to every process in the
      // group, kbdfs's own among them.
      guard let notepg, let namespace else { return }
      _ = try? Thread.spawn {
        if var group = try? namespace.open(notepg) { _ = try? group.writeText("interrupt") }
      }
    })
    let lock = Lock()  // the Keyboard's: the closures below run on the dispatcher's thread

    var kbd: TreeNode?
    var cons: TreeNode?
    /// After keys or messages arrive: the readers waiting may have them.
    func ready() {
      if let kbd { tree.ready(kbd) }
      if let cons { tree.ready(cons) }
    }

    kbd = tree.stream("kbd", NodeStream(
      take: { keyboard.takeKbd($0) },
      opened: { lock.withLock { keyboard.kbdOpen += 1 } },
      closed: { lock.withLock { keyboard.kbdOpen -= 1 } }))
    cons = tree.stream("cons", NodeStream(
      take: { keyboard.takeCons($0) },
      write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
        screen.show(data)
        return UInt32(data.count)
      }))
    tree.stream("consctl", NodeStream(
      take: { _ in [] },
      write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
        guard lock.withLock({ keyboard.control(String(decoding: data, as: UTF8.self)) }) else { throw .invalid }
        ready()  // rawon gives cons the line typed so far
        return UInt32(data.count)
      },
      opened: { lock.withLock { keyboard.consctlOpen += 1 } },
      closed: { lock.withLock { keyboard.consctlClosed() } }))
    tree.text("kbmap", read: { lock.withLock { keyboard.map.text } },
              write: { (text: String) throws(NodeError) in
                guard lock.withLock({ keyboard.map.apply(text) }) else { throw .invalid }
              })
    // The layout: its name, and a write of one's name loads that layout's map.
    tree.text("layout", read: { lock.withLock { keyboard.layout + "\n" } },
              write: { (text: String) throws(NodeError) in
                let name = String(decoding: text.utf8.filter { $0 != 0x0A && $0 != 0x20 }, as: UTF8.self)
                guard lock.withLock({ keyboard.setLayout(name) }) else { throw .invalid }
              })
    tree.text("layouts", read: { Keymap.layouts.map { $0 + "\n" }.joined() })
    tree.stream("kbin", NodeStream(
      take: { _ in [] },
      write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
        lock.withLock {
          keyboard.kbin(data)
        }
        ready()
        return UInt32(data.count)
      }))
    tree.stream("kbdin", NodeStream(
      take: { _ in [] },
      write: { (data: [UInt8]) throws(NodeError) -> UInt32 in
        lock.withLock { keyboard.kbdin(data) }
        ready()
        return UInt32(data.count)
      }))
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    do throws(Status) {
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
