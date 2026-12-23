// SPDX-License-Identifier: BSD-3-Clause

// bin/disk SD [create NAME TYPE SIZE | delete NAME | name NAME NEWNAME]
// (disk(1), D185): a disk's partitions and free space, listed and changed,
// through the sd(3) directory SD that serves it. The work is DiskTool's
// (lib/DiskTool.swift), which bin/disk-test runs too.

#if canImport(DiskTool)
import DiskTool
#endif
import Node
import Sys

@main struct DiskProgram {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    do throws(DiskFailure) {
      try DiskTool.run(Array(start.args.dropFirst()), in: ns) { print($0) }
    } catch {
      // To who asked, not the log.
      print("disk: " + error.text)
      Process.exit(code: 1)
    }
  }
}
