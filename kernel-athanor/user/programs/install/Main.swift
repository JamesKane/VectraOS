// [BM] install (install(8)): the system this image carries, in free space on a disk, beside the systems already there. The plan is InstallPlan's,
// the work Installer.swift's (Croi's installer over the disks' drivers, DiskTool and Fat32 in process).
import FDIO
import Sd
import InstallPlan
import Node
import Sys

func sayLine(_ text: String) { ProgramConsole.write(Array((text + "\n").utf8)) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
    var code: UInt64 = 0
    do throws(Status) {
        let started = try Startup.run(at: startup)
        guard let ns = Namespace.process else { throw Status.invalid }
        do throws(InstallFailure) { try Installer.run(Array(started.args.dropFirst()), in: ns) } catch {
            sayLine("install: FAILED: " + error.text)
            code = 1
        }
        if code == 0 { sayLine("install: passed") }
    } catch { code = 0xe000 | UInt64(error.rawValue) }
    Process.exit(code: code)
}
