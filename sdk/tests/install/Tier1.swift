// SPDX-License-Identifier: BSD-3-Clause

// bin/devloop-t1, tier 1 (boot-devloop): a full Swift program, linked
// against bootfs's shared libraries (D124, linkmap(6)), which `vx install`
// puts on a node's volume. It logs its version and arguments as
// devloop-app does, then runs until it is stopped.

import VectraOSLibc

@main struct DevloopT1 {
  static func main() {
    var line = "devloop-t1: version " + appVersion + " args"
    var separator = " "
    for a in CommandLine.arguments {
      line += separator + a
      separator = "|"
    }
    print(line)
    var minute = timespec(tv_sec: 60, tv_nsec: 0)
    while true { _ = nanosleep(&minute, nil) }
  }
}
