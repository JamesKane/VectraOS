// SPDX-License-Identifier: BSD-3-Clause

// bin/launch-test: the launcher's apps on the volume, natively (Apps.swift),
// with check-launch.sh on the host, which boots one disk twice: an app is
// installed and started in the first boot, and found installed in the second.

import Node
import Sys

/// A String's bytes are `text`'s.
func same(_ string: String, _ text: StaticString) -> Bool {
  unsafe string.utf8.elementsEqual(UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount))
}

/// Whether `text` has the line `line` (bytes).
func hasLine(_ text: String, _ line: StaticString) -> Bool {
  var current: [UInt8] = []
  for b in text.utf8 {
    if b == 0x0A {
      if same(String(decoding: current, as: UTF8.self), line) { return true }
      current = []
    } else {
      current.append(b)
    }
  }
  return false
}

/// Whether `text` holds `part` anywhere (bytes: Embedded String has no contains).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  var i = 0
  while i + p.count <= t.count {
    if t[i..<(i + p.count)].elementsEqual(p) { return true }
    i += 1
  }
  return false
}

@main struct AppsTest {
  static func main() {
    guard let ns = try? Namespace(Startup.current) else { return check(false, "a namespace") }
    print("swift: launch started")
    // Its first use of the volume, which waits while that is locked.
    if (try? ns.open("/data/apps/va")) == nil {
      volumeApps(ns)
      print("swift: launch passed")
    } else {
      keptApps(ns)
      print("swift: launch kept passed")
    }
    Process.exit(code: 0)
  }
}
