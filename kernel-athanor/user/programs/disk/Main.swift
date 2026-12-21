// SPDX-License-Identifier: BSD-3-Clause

// disk SD [create NAME TYPE SIZE | delete NAME | name NAME NEWNAME] (disk(1)): a disk's partitions and free space, listed and changed, through the
// sd(3) directory SD that blkd serves. The work is DiskTool's (user/disktool).
import DiskTool
import FDIO
import Node
import Sys

func say(_ text: String) { FS.writeConsole(Array((text + "\n").utf8)) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do {
        let started = try Startup.run(at: startup)
        // Output goes to the terminal's console if one is mounted (FDIO), and every mount is the namespace's.
        var i: UInt32 = 0
        while Int(i) < started.names.count {
            if started.names[Int(i)] == "/mnt/term", let h = started.take(HandleType.nsDir, argument: i) {
                try FS.mount("/mnt/term", h)
                break
            }
            i += 1
        }
        let ns = Namespace(started)
        do throws(DiskFailure) { try DiskTool.run(Array(started.args.dropFirst()), in: ns, say: say) } catch {
            say("disk: " + error.text)
            code = 1
        }
    } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
