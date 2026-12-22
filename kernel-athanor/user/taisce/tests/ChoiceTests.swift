// SPDX-License-Identifier: BSD-3-Clause

// Which disk taisced takes, over disks described in memory: above all that a
// disk that may not be written is passed over before anything on it is
// looked at, whatever it holds.

import Testing
@testable import VolumeChoice

private struct Machine {
  /// Each disk's `ctl`, nil for one that can't be read, and what its files hold.
  var units: [(name: String, unit: VolumeChoice.Unit?, holds: [String: VolumeChoice.Contents])] = []

  func choose() -> (path: String?, passed: [String], looked: [String]) {
    var passed: [String] = [], looked: [String] = []
    let path = VolumeChoice.choose(units.map(\.name), unit: { n in units.first { $0.name == n }!.unit }, contents: { path in
      looked.append(path)
      for u in units { for (file, c) in u.holds where u.name + "/" + file == path { return c } }
      return .other
    }, passed: { name, _ in passed.append(name) })
    return (path, passed, looked)
  }
}

private func unit(_ parts: [String], readOnly: Bool = false) -> VolumeChoice.Unit { VolumeChoice.Unit(readOnly: readOnly, partitions: parts) }

@Test func aReadOnlyDiskIsNeverChosenNorLookedAt() {
  let held: [[String: VolumeChoice.Contents]] = [["taisce": .volume], ["taisce": .blank], ["data": .volume], ["data": .blank]]
  for holds in held {
    let parts = holds["taisce"] == nil ? [] : ["taisce"]
    for u in [unit(parts, readOnly: true), nil] {
      let c = Machine(units: [("/dev/sdN0", u, holds)]).choose()
      #expect(c.path == nil && c.passed == ["/dev/sdN0"] && c.looked.isEmpty)
      // One that may be written is taken after it.
      let next = Machine(units: [("/dev/sdN0", u, holds), ("/dev/sdF0", unit(parts), holds)]).choose()
      #expect(next.path == "/dev/sdF0/" + (parts.first ?? "data") && next.passed == ["/dev/sdN0"])
    }
  }
}

@Test func aDiskThatMayBeWrittenIsTakenForAVolumeOrABlankPlace() {
  func path(_ parts: [String], _ holds: [String: VolumeChoice.Contents]) -> String? {
    Machine(units: [("/dev/sdF1", unit(parts), holds)]).choose().path
  }
  #expect(path([], ["data": .volume]) == "/dev/sdF1/data")
  #expect(path([], ["data": .blank]) == "/dev/sdF1/data")
  #expect(path([], ["data": .other]) == nil)
  #expect(path(["esp", "home"], ["home": .volume]) == "/dev/sdF1/home")
  // An empty partition is only taken by its name, and a disk with a table never whole.
  #expect(path(["esp", "home"], ["home": .blank, "data": .blank]) == nil)
  #expect(path(["esp", "taisce"], ["taisce": .blank]) == "/dev/sdF1/taisce")
  #expect(path(["taisce"], ["taisce": .other, "data": .volume]) == nil)
}

@Test func theFirstDiskNamedThatServesIsTaken() {
  let c = Machine(units: [("/dev/sdF2", unit(["esp"]), [:]), ("/dev/sdF1", unit([]), ["data": .volume]), ("/dev/sdF0", unit([]), ["data": .blank])]).choose()
  #expect(c.path == "/dev/sdF1/data" && c.passed.isEmpty)
  #expect(c.looked == ["/dev/sdF2/esp", "/dev/sdF1/data"])
}
