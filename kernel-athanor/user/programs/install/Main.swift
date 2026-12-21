// [BM] install (install(8)): the system this image carries, in free space on a disk, beside the systems already there. The plan is InstallPlan's,
// the work Installer.swift's (Croi's installer over blkd, DiskTool and Fat32 in process).
import FDIO
import GPT
import InstallPlan
import Node
import Sys

func sayLine(_ text: String) { FS.writeConsole(Array((text + "\n").utf8)) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do {
        let started = try Startup.run(at: startup)
        var i: UInt32 = 0
        while Int(i) < started.names.count {
            if started.names[Int(i)] == "/mnt/term", let h = started.take(HandleType.nsDir, argument: i) { try FS.mount("/mnt/term", h); break }
            i += 1
        }
        let ns = Namespace(started)
        do throws(InstallFailure) { try Installer.run(Array(started.args.dropFirst()), in: ns) } catch {
            sayLine("install: FAILED: " + error.text)
            code = 1
        }
        if code == 0 { sayLine("install: passed") }
    } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
