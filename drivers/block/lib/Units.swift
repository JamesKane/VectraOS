// SPDX-License-Identifier: BSD-3-Clause

// A block driver's program: a tree with a directory (sd(3)) for each disk it
// drives, named by its class's letter and a number, `sdF0`, `sdF1`, and a
// text file named for the driver that says how each is. A program that was
// handed several controllers serves them all; a disk that wouldn't start
// keeps its number, so that the others' names don't move.

import IPC
import Node
import Sys

public final class SdUnits: @unchecked Sendable {
  /// `virtio-blk`, the status file's name.
  let driver: String
  let letter: String
  let dispatcher: IPCDispatcher
  let tree: NodeTree
  var units: [SdUnit] = []
  var statuses: [(name: String, text: () -> String)] = []

  public init(driver: String, letter: String) throws(Status) {
    self.driver = driver
    self.letter = letter
    dispatcher = try IPCDispatcher()
    tree = NodeTree(dispatcher: dispatcher)
  }

  /// The next unit: the disk `start` makes, with the line said of it and
  /// what the status file says of it, now and later.
  public func add(_ start: () throws(Status) -> (disk: Disk, line: String, status: () -> String)) {
    let name = "sd" + letter + String(statuses.count)
    do throws(Status) {
      let (disk, line, status) = try start()
      // On a dispatcher of its own: the tree waits on its thread for a
      // mount's answers, and the unit's partitions are read first, through
      // the interrupt thread.
      let disks = try IPCDispatcher()
      let unit = SdUnit(disk, dispatcher: disks)
      _ = try Thread.spawn { try? disks.run() }.release()
      _ = tree.mount(name, try unit.channel())
      units.append(unit)
      statuses.append((name, status))
      print(driver + ": " + name + ": " + line + ", " + String(unit.partitions.count - 1) + " partition(s)")
    } catch {
      let failed = "FAILED: status " + String(error.rawValue)
      statuses.append((name, { failed + "\n" }))
      print(driver + ": " + name + ": " + failed)
    }
  }

  /// Serves the tree on `export`. It doesn't return while it is served.
  public func serve(_ export: consuming Handle) throws(Status) {
    if statuses.isEmpty { print(driver + ": no device") }
    tree.text(driver, read: { [self] in
      var out = ""
      for s in statuses { out += "unit " + s.name + "\n" + s.text() }
      return out
    })
    try tree.serve(export)
    try dispatcher.run()
  }
}
