// SPDX-License-Identifier: BSD-3-Clause

// Which partition fs takes, over disks described in memory: above all that
// one on a disk that may not be written is passed over before anything on it
// is looked at, and that one that holds something is never made anew.

import Sd
import Testing
@testable import FsServer

private struct Machine {
  var places: [VolumeChoice.Place] = []
  var holds: [String: VolumeChoice.Contents] = [:]

  mutating func add(_ path: String, _ contents: VolumeChoice.Contents, readOnly: Bool? = false, partitions: Int = 1) {
    var text = "geometry 131072 512\npart data 0 131072\n"
    for i in 0..<partitions { text += "part p\(i) 2048 4096\n" }
    if let readOnly { text += readOnly ? "readonly 1\n" : "readonly 0\n" }
    places.append(VolumeChoice.Place(path: path, control: SdControl(text)))
    holds[path] = contents
  }

  func choose(formatting: Bool = true) -> (path: String?, format: Bool, passed: [String], looked: [String]) {
    var passed: [String] = [], looked: [String] = []
    let c = VolumeChoice.choose(places, formatting: formatting, contents: { path in
      looked.append(path)
      return holds[path]!
    }, passed: { path, why in passed.append(path + ": " + why) })
    return (c?.path, c?.format ?? false, passed, looked)
  }
}

@Test func aReadOnlyDiskIsNeverChosenNorLookedAt() {
  for contents in [VolumeChoice.Contents.volume, .blank, .other] {
    // One that says so, and one that doesn't say that it isn't.
    for readOnly in [true, nil] as [Bool?] {
      var m = Machine()
      m.add("/dev/sdN0/taisce", contents, readOnly: readOnly)
      let alone = m.choose()
      #expect(alone.path == nil && alone.looked.isEmpty && alone.passed == ["/dev/sdN0/taisce: read-only"])
      m.add("/dev/sdF0/taisce", .blank)
      let next = m.choose()
      #expect(next.path == "/dev/sdF0/taisce" && next.format && next.looked == ["/dev/sdF0/taisce"])
    }
  }
}

@Test func aDiskWhoseControlCannotBeReadIsNeverLookedAt() {
  var m = Machine()
  m.places.append(VolumeChoice.Place(path: "/dev/sdN0/taisce", control: nil))
  let c = m.choose()
  #expect(c.path == nil && c.looked.isEmpty && c.passed == ["/dev/sdN0/taisce: its ctl can't be read"])
}

@Test func whatHoldsSomethingElseIsNeverMadeAnew() {
  var m = Machine()
  m.add("/dev/sdF0/taisce", .other)
  #expect(m.choose().path == nil)
  #expect(m.choose().passed == ["/dev/sdF0/taisce: it holds something else"])
  m.add("/dev/sdF1/taisce", .blank)
  let c = m.choose()
  #expect(c.path == "/dev/sdF1/taisce" && c.format)
}

@Test func aVolumeWinsOverABlankPartitionNamedFirst() {
  var m = Machine()
  m.add("/dev/sdF0/taisce", .blank)
  m.add("/dev/sdF1/taisce", .volume)
  m.add("/dev/sdF2/taisce", .volume)
  let c = m.choose()
  #expect(c.path == "/dev/sdF1/taisce" && !c.format)
}

@Test func nothingIsMadeUnlessAskedFor() {
  var m = Machine()
  m.add("/dev/sdF0/taisce", .blank)
  let c = m.choose(formatting: false)
  #expect(c.path == nil && c.passed == ["/dev/sdF0/taisce: it is blank"])
}

@Test func aWholeDiskIsTakenOnlyWithoutPartitions() {
  var m = Machine()
  m.add("/dev/sdF1/data", .blank, partitions: 2)
  let c = m.choose()
  #expect(c.path == nil && c.looked.isEmpty && c.passed == ["/dev/sdF1/data: it has partitions"])
  var whole = Machine()
  whole.add("/dev/sdF1/data", .blank, partitions: 0)
  #expect(whole.choose().path == "/dev/sdF1/data")
}
