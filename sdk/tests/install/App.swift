// SPDX-License-Identifier: BSD-3-Clause

// bin/devloop-app, tier 0 (kernel-athanor/tools/devloop.sh): the program `vx install` puts on a
// node's volume from this machine (vx-install(1)). It logs its version and
// its arguments, name first, a `|` between, as one line of the system's
// log, then runs until it is stopped. Version1.swift or Version2.swift
// says which build it is.

import Sys

@main struct DevloopApp {
  static func main() {
    var line = "devloop-app: version " + appVersion + " args"
    var separator = " "
    for a in Startup.current.args {
      line += separator + a
      separator = "|"
    }
    print(line)
    while true { sleep(until: Int64.max) }
  }
}
