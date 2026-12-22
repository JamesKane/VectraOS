// SPDX-License-Identifier: BSD-3-Clause

// A removable unit (a stick under xhci(3)): a disk of no sectors until a
// medium comes, its partitions the medium's, and a file opened on one
// medium staying on it when another comes.

import IPC
import Node
import Sd
import Sys
import Testing

@Test func aRemovableUnitFollowsItsMedium() throws {
  let dispatcher = try IPCDispatcher()
  let unit = SdUnit(dispatcher: dispatcher)
  let d = dispatcher
  _ = try Sys.Thread.spawn { try? d.run() }.release()
  defer { dispatcher.stop() }
  // The one channel a mount holds, kept across the media.
  var dir = NodeIPC.NodeClient(channel: try unit.channel())
  var ctl = try dir.open("ctl")
  #expect(try ctl.readText() == "inquiry none\ngeometry 0 512\nalignment 512 0\npart data 0 0\nreadonly 0\n")
  var empty = try dir.open("data")
  #expect(try empty.read(offset: 0, max: 16).isEmpty)
  #expect(throws: (any Error).self) { try empty.write(offset: 0, [UInt8](repeating: 1, count: 512)) }

  let a = RecordedDisk(sectors: 4096)
  writeGPT(a, [("esp", 34, 99), ("taisce", 100, 1099)])
  unit.change(to: a)
  var again = try dir.open("ctl")
  #expect(try again.readText().contains("part taisce 100 1100\n"))
  var taisce = try dir.open("taisce")
  let block = [UInt8](repeating: 7, count: 1024)
  #expect(try taisce.write(offset: 0, block) == 1024)
  #expect(a.bytes(100, 1024) == block)

  // Another medium: the directory is its, and the file kept is still a's.
  let b = RecordedDisk(sectors: 4096)
  writeGPT(b, [("other", 50, 99)])
  unit.change(to: b)
  var seen = try dir.open("ctl")
  let text = try seen.readText()
  #expect(text.contains("part other 50 100\n") && !text.contains("taisce"))
  #expect(throws: (any Error).self) { try dir.open("taisce") }
  #expect(try taisce.write(offset: 0, [UInt8](repeating: 9, count: 512)) == 512)
  #expect(a.bytes(100, 512) == [UInt8](repeating: 9, count: 512) && b.bytes(100, 512) == [UInt8](repeating: 0, count: 512))

  // It goes: no medium again.
  unit.change(to: nil)
  var gone = try dir.open("ctl")
  #expect(try gone.readText() == "inquiry none\ngeometry 0 512\nalignment 512 0\npart data 0 0\nreadonly 0\n")
}
