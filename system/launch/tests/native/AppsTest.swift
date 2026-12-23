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

/// `clock` in this program's manifest: a handle that sets the machine's time for every program, and does nothing else.
func theClock() {
  guard let clock = Startup.current.take(HandleType.info(HandleType.clock)) else { return check(false, "a service whose manifest says clock is given one") }
  let day: Int64 = 86_400_000_000_000, at = Clock.now(), before = Clock.realtime(), seconds = UInt64(before / 1_000_000_000)
  check((try? Clock.setUTC(clock, seconds: seconds + 86_400, counter: at)) != nil, "it sets the time")
  let later = Clock.realtime()
  check(later - before > day - 2_000_000_000, "a day later at once")
  check((try? Clock.setUTC(clock, seconds: 0, counter: at)) == nil, "not to no time")
  check((try? Clock.setUTC(clock, seconds: seconds, counter: Clock.now() + Clock.hz * 1000)) == nil, "nor by a counter to come")
  check(Clock.realtime() >= later, "and neither changed it")
  check((try? Clock.setUTC(clock, seconds: seconds, counter: at)) != nil && Clock.realtime() < before + day / 2, "it goes back too")
  check(sys(Call.lease, 13, clock.raw, 1).status != 0, "it does not restart the machine")
}

@main struct AppsTest {
  static func main() {
    guard let ns = try? Namespace(Startup.current) else { return check(false, "a namespace") }
    print("swift: launch started")
    theClock()
    // Its first use of the volume, which waits while that is locked.
    if (try? ns.open("/data/apps/va")) == nil {
      // Programs are pushed to a cpu image alone (etc/launcher/push): here the launcher made no place for them.
      check((try? ns.open("/data/bin")) == nil, "no /dev/bin to push to in an image that takes none")
      volumeApps(ns)
      print("swift: launch passed")
    } else {
      keptApps(ns)
      print("swift: launch kept passed")
    }
    Process.exit(code: 0)
  }
}
