// SPDX-License-Identifier: BSD-3-Clause

// bin/launch-app: the program the launcher's boot test installs on the
// volume (D188) and starts with arguments. It writes its arguments, name
// first and `|` between, to `/data/<its name>.args`, then runs until it is
// killed, so the test reads what it was started with from the volume and
// its state from the launcher's status.

import IPC
import Node
import Sys

@main struct LaunchApp {
  static func main() {
    let start = Startup.current
    guard let ns = try? Namespace(start) else { Process.exit(code: 98) }
    var line: [UInt8] = []
    for (i, a) in start.args.enumerated() {
      if i > 0 { line.append(UInt8(ascii: "|")) }
      line += Array(a.utf8)
    }
    line.append(0x0A)
    let name = start.args.first ?? "launch-app"
    // Made, or cut to nothing if an earlier start left it.
    let path = "/data/" + name + ".args"
    if (try? ns.create(path, kind: .file)) == nil { try? ns.wstat(path, NodeIPC.Wstat(size: 0)) }
    guard var file = try? ns.open(path), (try? file.write(offset: 0, line)) != nil else { Process.exit(code: 97) }
    while true { sleep(until: Int64.max) }
  }
}
