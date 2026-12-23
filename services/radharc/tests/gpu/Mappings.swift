// SPDX-License-Identifier: BSD-3-Clause

// compose-test's count of what windows cost Radharc: the `mappings` line of its status with no window of ours, with eight that
// have each presented a frame drawn by the CPU, and once they are closed, when it is back where it was. Radharc's memory of a
// closed window is let go after the close returns, so the last is waited for.

import Node
import Sys
import VX

/// `mappings 28 windows 2 images 2` of Radharc's status: its three numbers.
private func counted(_ ns: Namespace) -> (mappings: Int, windows: Int, images: Int)? {
  guard let l = lines(ns, "/svc/windows/status").first(where: { $0.starts(with: Array("mappings ".utf8)) }) else { return nil }
  let w = l.split(separator: 0x20)
  guard w.count == 6 else { return nil }
  var n: [Int] = []
  for k in [1, 3, 5] {
    guard w[k].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
    n.append(w[k].reduce(0) { $0 * 10 + Int($1) - 0x30 })
  }
  return (n[0], n[1], n[2])
}

private func say(_ when: String, _ c: (mappings: Int, windows: Int, images: Int)) {
  print("compose-test: radharc \(when): mappings \(c.mappings) windows \(c.windows) images \(c.images)")
}

/// Radharc's mappings now, said as `when`.
func sayMappings(_ ns: Namespace, _ when: String) {
  if let c = counted(ns) { say(when, c) }
}

func mappingsCheck(_ ns: Namespace) {
  guard var loop = try? Loop(), let before = counted(ns) else {
    check(false, "Radharc's status has its mappings")
    return
  }
  say("before the windows", before)
  let count = 8
  var open: [WindowID] = []
  for n in 0..<count {
    do throws(WindowError) { open.append(try loop.openWindow("mappings-\(n)", width: 160, height: 100)) } catch {
      check(false, "window \(n) of \(count) opens (\(error))")
      break
    }
  }
  var presented: [WindowID] = []
  let deadline = Clock.monotonic() + 30_000_000_000
  while presented.count < open.count && Clock.monotonic() < deadline {
    for e in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 50_000_000)) {
      guard case .configure(let c) = e.payload, open.contains(e.window), !presented.contains(e.window),
        let surface = loop.cpuSurface(e.window)
      else { continue }
      if (try? loop.present(e.window, surface, configSeq: c.configSeq)) != nil { presented.append(e.window) }
    }
  }
  check(presented.count == count, "\(count) windows present a frame each (\(presented.count))")
  if let most = counted(ns) {
    say("with \(presented.count) windows more", most)
    check(most.windows == before.windows + count, "its status counts them")
  }
  for w in open { loop.closeWindow(w) }
  var after = counted(ns) ?? before
  while after.mappings != before.mappings && Clock.monotonic() < deadline {
    for _ in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 50_000_000)) {}
    after = counted(ns) ?? after
  }
  say("with them closed", after)
  check(after.windows == before.windows && after.images == before.images, "the closed windows and their images are gone")
  // The loop's own connection may stay for its next window: one mapping, whatever the windows were.
  check(after.mappings <= before.mappings + 1, "Radharc let go of what it mapped for them (\(before.mappings) before, \(after.mappings) after)")
}
