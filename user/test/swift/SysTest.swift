// SPDX-License-Identifier: BSD-3-Clause

import Node
import Sys

/// Sys, IPC and Node in a program on the floor (kernel-athanor/programs.cmake's
/// systest), as two services: `serve` exports a small tree, and `suite`,
/// which mounts it at /peer, runs the checks. `child` is a program the
/// suite starts with descriptors (ChildSuite.swift).
@main
struct SysTest {
    static func main() {
        let args = Startup.current.args
        if args.count > 2, args[1] == "child" { ChildProgram.run(args[2]) }
        if args.count > 1, args[1] == "serve" {
            do throws(Status) { try SysPeer.serve() } catch { Process.fail("systest: can't serve: \(error.rawValue)") }
        }
        SysSuite.run()
        NodeSuite.run()
        IPCSuite.run()
        ChildSuite.run()
    }
}
