// SPDX-License-Identifier: BSD-3-Clause

// deskbar's tree (deskbar(4)): `status`, where the panel is and, while a menu is open, where it is and where each of its items is, all
// in the screen's pixels, so a test can find and press a row. Made after each frame, from the frame's own layout.

import AccessTree
import IPC
import Kit
import KitPlatform
import Node
import Sys

/// The status text, made on the loop's thread and read on the server's.
final class StatusText: @unchecked Sendable {
  let text = Locked<String>("")
}

/// Serves `status` on the endpoint the launcher gave (`export`), if it gave one.
func serveStatus(_ started: inout Started, _ status: StatusText) throws {
  guard let endpoint = started.take(HandleType.user0) else { return }
  let tree = Tree()
  let view = tree.makeView()
  _ = view.text("status", read: { status.text.withLock { $0 } })
  ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
  ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
  let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
  var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
  server.connection.deferral = tree.deferral
  ipcAfterServe = { tree.commitWaits() }
  _ = try Thread.spawn { try? service.serve(&server) }.release()
}

enum StatusReport {
  /// `ready`, `scale S` (120ths), `panel X Y W H`, `lamp dark` or `lamp` and the holders, `button X Y W H VectraOS` (the menu's name),
  /// then, while a menu is open, `menu open X Y W H` for each level and `item X Y W H LABEL` for each of its rows: laid out in the
  /// panel's logical pixels and given in the screen's (`panel` plus the scale times the place).
  static func make(panel p: (x: Int32, y: Int32, width: Int32, height: Int32)?, scale: Int, access: [AccessNode], menuOpen: Bool,
                   lamp: [String]) -> String {
    var out: [UInt8] = []
    func line(_ s: String) { out += Array(s.utf8); out.append(0x0A) }
    line("ready")
    line("scale \(scale)")
    guard let p else { return String(decoding: out, as: UTF8.self) }
    line("panel \(p.x) \(p.y) \(p.width) \(p.height)")
    if lamp.isEmpty { line("lamp dark") } else {
      var s = "lamp"
      for name in lamp { s += " "; s += name }
      line(s)
    }
    let k = Float(scale) / 120
    for n in access {
      let name = n.role == .menu && isName(n.label)
      let menu = n.role == .menu && !name
      guard name || (menuOpen && (menu || n.role == .menuItem)), n.width > 0, n.height > 0 else { continue }
      let x = p.x + Int32((n.x * k).rounded()), y = p.y + Int32((n.y * k).rounded())
      let w = Int32((n.width * k).rounded()), h = Int32((n.height * k).rounded())
      if name {
        line("button \(x) \(y) \(w) \(h) VectraOS")
      } else if menu {
        line("menu open \(x) \(y) \(w) \(h)")
      } else {
        line("item \(x) \(y) \(w) \(h) " + n.label)
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// Whether `label` is the menu's name in the panel, "VectraOS", not a menu level (compared by bytes).
  static func isName(_ label: String) -> Bool {
    let want: StaticString = "VectraOS"
    var i = 0
    for b in label.utf8 {
      if i >= want.utf8CodeUnitCount || want.utf8Start[i] != b { return false }
      i += 1
    }
    return i == want.utf8CodeUnitCount
  }
}
