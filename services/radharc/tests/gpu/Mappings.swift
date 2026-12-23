// SPDX-License-Identifier: BSD-3-Clause

// compose-test's count of what windows cost Radharc: the `mappings` line of its status with no window of ours, then twice over
// with eight that have each presented a frame drawn by the CPU, and once they are closed. What the first eight leave may be kept
// (`kept`); a leak is what the second eight leave beside it. Radharc's memory of a closed window is let go after the close
// returns, so each count is waited for.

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

/// What eight windows were seen to do: how many presented, and Radharc's counts with them open and once they are closed.
private struct Eight {
  var presented = 0
  var open: (mappings: Int, windows: Int, images: Int)
  var closed: (mappings: Int, windows: Int, images: Int)
}

private let eight = 8

func mappingsCheck(_ ns: Namespace) {
  guard var loop = try? Loop() else { return check(false, "a loop for the windows") }
  let tries = 3
  for n in 1...tries {
    guard let before = counted(ns) else { return check(false, "Radharc's status has its mappings") }
    say("before the windows", before)
    // What Radharc may have gained once they are closed: the loop's connection, which stays for its next window, and an upload
    // buffer for the frame and the image of each window that was open before, which the GPU's renderer makes when it first draws it.
    let kept = 1 + 2 * before.windows
    guard let first = eightWindows(ns, &loop, before, "the first eight", atMost: before.mappings + kept),
      let second = eightWindows(ns, &loop, before, "the second eight", atMost: first.closed.mappings)
    else { return check(false, "Radharc's status has its mappings with the windows") }
    // Another program's window that opened or closed meanwhile is in the counts: they are taken again, from the desk as it is now.
    let ours = [first, second].allSatisfy { $0.open.windows == before.windows + eight && $0.closed.windows == before.windows }
    if !ours && n < tries {
      print("compose-test: another program's window came or went (\(before.windows) before, \(second.closed.windows) after): counted again")
      continue
    }
    for (e, which) in [(first, "the first eight"), (second, "the second eight")] {
      check(e.presented == eight, "\(which) present a frame each (\(e.presented))")
      check(e.open.windows == before.windows + eight, "its status counts \(which)")
      check(e.closed.windows == before.windows && e.closed.images == before.images, "\(which) and their images are gone")
    }
    check(first.closed.mappings <= before.mappings + kept,
          "Radharc keeps at most \(kept) mappings after the first eight (\(before.mappings) before, \(first.closed.mappings) after)")
    check(second.closed.mappings <= first.closed.mappings,
          "Radharc let go of all it mapped for the second eight (\(first.closed.mappings) before, \(second.closed.mappings) after)")
    return
  }
}

/// Eight windows opened, presented and closed; Radharc's mappings then, once they are `atMost` or the time is up.
private func eightWindows(
  _ ns: Namespace, _ loop: inout Loop, _ before: (mappings: Int, windows: Int, images: Int), _ which: String, atMost: Int
) -> Eight? {
  var open: [WindowID] = []
  for n in 0..<eight {
    do throws(WindowError) { open.append(try loop.openWindow("mappings-\(n)", width: 160, height: 100)) } catch {
      print("compose-test: window \(n) of \(which) doesn't open: \(error.description)")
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
  let most = counted(ns)
  if let most { say("with \(which)", most) }
  for w in open { loop.closeWindow(w) }
  var after = counted(ns)
  while Clock.monotonic() < deadline {
    if let a = after, a.mappings <= atMost, a.windows == before.windows, a.images == before.images { break }
    for _ in loop.wait(until: Deadline(ns: Deadline.now.ns &+ 50_000_000)) {}
    after = counted(ns) ?? after
  }
  guard let most, let after else { return nil }
  say("with \(which) closed", after)
  return Eight(presented: presented.count, open: most, closed: after)
}
