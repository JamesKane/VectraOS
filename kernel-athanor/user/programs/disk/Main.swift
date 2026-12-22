// SPDX-License-Identifier: BSD-3-Clause

// disk SD [create NAME TYPE SIZE | delete NAME | name NAME NEWNAME] (disk(1)): a disk's partitions and free space, listed and changed, through the
// sd(3) directory SD that a disk's driver serves. The work is DiskTool's (user/disktool).
import DiskTool
import FDIO
import Node
import Sys

func say(_ text: String) { ProgramConsole.write(Array((text + "\n").utf8)) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do throws(Status) {
        let started = try Startup.run(at: startup)
        guard let ns = Namespace.process else { throw Status.invalid }
        do throws(DiskFailure) { try DiskTool.run(Array(started.args.dropFirst()), in: ns, say: say) } catch {
            say("disk: " + error.text)
            code = 1
        }
    } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
