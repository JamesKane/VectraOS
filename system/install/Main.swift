// SPDX-License-Identifier: BSD-3-Clause

// bin/install [--disk SD] [--esp new|NAME|#N] [--esp-size SIZE] [--taisce SIZE|rest]
// [--place first|last] [--stick SD] [--yes] (install(8), D192): the system
// the installer image carries, in free space on a disk, beside the systems
// already there. The plan is Plan.swift's, the work Installer.swift's.

import InstallPlan
import Node
import Sys

@main struct InstallProgram {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    do throws(InstallFailure) {
      try Installer.run(Array(start.args.dropFirst()), in: ns)
    } catch {
      print("install: FAILED: " + error.text)
      Process.exit(code: 1)
    }
    print("install: passed")
    Process.exit(code: 0)
  }
}
