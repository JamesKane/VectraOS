// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// Sys, IPC and Node in a program on the floor (kernel-athanor/programs.cmake's
/// systest), as two services: `serve` exports a small tree, and `suite`,
/// which mounts it at /peer, runs the checks.
@main
struct SysTest {
    static func main() {
        if Startup.current.args.count > 1, Startup.current.args[1] == "serve" {
            do throws(Status) { try SysPeer.serve() } catch { Process.fail("systest: can't serve: \(error.rawValue)") }
        }
        SysSuite.run()
    }
}
