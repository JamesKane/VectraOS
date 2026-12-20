// SPDX-License-Identifier: BSD-3-Clause

// What a session's windows say they show, for the apps' own boot checks: the labels and values of the accessibility tree the last frame built
// (what that frame drew, since a frame is built and drawn together). Read in `afterFrame`, a frame is complete; never between.

import AccessTree
import Kit

extension Session {
  /// Whether some node of some window's last frame has `needle` in its label or its value (compared by bytes).
  public func shows(_ needle: StaticString) -> Bool {
    for w in windows {
      for n in w.runner.ui.access where Self.holds(n.label, needle) || Self.holds(n.value, needle) { return true }
    }
    return false
  }

  /// How many nodes of the windows' last frames are of `role`.
  public func count(_ role: Role) -> Int {
    var n = 0
    for w in windows { for node in w.runner.ui.access where node.role == role { n += 1 } }
    return n
  }

  static func holds(_ text: String, _ needle: StaticString) -> Bool {
    let want = needle.utf8CodeUnitCount
    if want == 0 { return true }
    let t = Array(text.utf8)
    if t.count < want { return false }
    var i = 0
    while i + want <= t.count {
      var j = 0
      while j < want && t[i + j] == needle.utf8Start[j] { j += 1 }
      if j == want { return true }
      i += 1
    }
    return false
  }

  /// Every label and value, one per node, `label=value` and `;` between: for finding what an app shows.
  public func summary() -> String {
    var out: [UInt8] = []
    for w in windows {
      for n in w.runner.ui.access where !n.label.isEmpty || !n.value.isEmpty {
        out += Array(n.label.utf8)
        out.append(0x3D)
        out += Array(n.value.utf8)
        out.append(0x3B)
      }
    }
    return String(decoding: out, as: UTF8.self)
  }
}
