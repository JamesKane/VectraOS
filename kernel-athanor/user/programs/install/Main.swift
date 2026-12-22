// [BM] install (install(8)): the system this image carries, in free space on a disk, beside the systems already there. The plan is InstallPlan's,
// the work Installer.swift's (Croi's installer over the disks' drivers, DiskTool and Fat32 in process).
import Sd
import InstallPlan
import Node
import Sys

func sayLine(_ text: String) { print(text) }

@main struct InstallProgram {
  static func main() {
    guard let ns = Namespace.process else { Process.fail("install: no namespace") }
    do throws(InstallFailure) { try Installer.run(Array(Startup.current.args.dropFirst()), in: ns) } catch {
      sayLine("install: FAILED: " + error.text)
      Process.exit(code: 1)
    }
    sayLine("install: passed")
    Process.exit(code: 0)
  }
}
