// SPDX-License-Identifier: BSD-3-Clause

// plumb sends one message to the plumber's `send`, as plumb(6) lays it
// out: the way a person opens a folder from rc (the HIG audit's FB3:
// writing a name to a port, which is for reading, is refused).

import Commands
import Testing

@Test func plumbSendsTheWordsAsOneTextMessage() throws {
  let rig = try Rig()
  defer { rig.stop() }
  let r = rig.run("plumb", "/data", pwd: "/t")
  #expect(r.status == "" && r.errors.isEmpty)
  #expect(rig.sent.messages == ["plumb\n\n/t\ntext\n\n5\n/data"])
}

@Test func plumbTakesAPortATypeAttributesAndADirectory() throws {
  let rig = try Rig()
  defer { rig.stop() }
  let r = rig.run("plumb", "-d", "folder", "-t", "folder", "-a", "x=1", "-w", "/lib", "a", "b")
  #expect(r.status == "")
  #expect(rig.sent.messages == ["plumb\nfolder\n/lib\nfolder\nx=1\n3\na b"])
}

@Test func plumbWithNothingToSendSaysHowItIsUsed() throws {
  let rig = try Rig()
  defer { rig.stop() }
  let r = rig.run("plumb")
  #expect(r.status != "" && r.errors.first?.hasPrefix("usage: plumb") == true)
  #expect(rig.sent.messages.isEmpty)
}
