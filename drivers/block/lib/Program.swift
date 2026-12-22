// SPDX-License-Identifier: BSD-3-Clause

// A block driver's program, the host of one disk (devmgr(8)): its tree has
// `sd`, the disk's directory (sd(3)), which devmgr puts at /dev/sdF<n> or
// /dev/sdN<n>, and `status`, a text that says how the disk is. With a disk
// that wouldn't start there is only `status`, and devmgr gives no name.

import IPC
import Node
import Sys

public enum SdProgram {
  /// What `status` asks, on the tree's thread alone.
  final class Said: @unchecked Sendable {
    let text: () -> String
    init(_ text: @escaping () -> String) { self.text = text }
  }

  /// Serves the disk `start` makes on `export`, for the program's life:
  /// `line` is said of it once, and `status` is asked at each read.
  public static func run(_ driver: String, _ export: consuming Handle,
                         _ start: () throws(Status) -> (disk: Disk, line: String, status: () -> String)) throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    var text: () -> String
    do throws(Status) {
      let (disk, line, status) = try start()
      // On a dispatcher of its own: the tree waits on its thread for a
      // mount's answers, and the unit's partitions are read first, through
      // the interrupt thread.
      let disks = try IPCDispatcher()
      let unit = SdUnit(disk, dispatcher: disks)
      _ = try Thread.spawn { try? disks.run() }
      _ = tree.mount("sd", try unit.channel())
      text = status
      print(driver + ": " + line + ", " + String(unit.partitions.count - 1) + " partition(s)")
    } catch {
      let failed = "FAILED: status " + String(error.rawValue)
      text = { failed + "\n" }
      print(driver + ": " + failed)
    }
    let status = Said(text)
    tree.text("status", read: { status.text() })
    try tree.serve(export)
    try dispatcher.run()
  }
}
