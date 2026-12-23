// SPDX-License-Identifier: BSD-3-Clause

import Testing

@testable import Mali

@Test func aHaltedMCULetsTheMachineRebootWithItsPowerOn() {
  var asked = 0
  #expect(Farewell.mayReboot(halted: true) { asked += 1; return false })
  #expect(asked == 0)
}

@Test func anMCUThatRunsOnIsPoweredOffBeforeTheReboot() {
  var asked = 0
  #expect(Farewell.mayReboot(halted: false) { asked += 1; return true })
  #expect(asked == 1)
}

@Test func anMCUThatNeitherHaltsNorLosesItsPowerKeepsTheMachineUp() {
  #expect(!Farewell.mayReboot(halted: false) { false })
}
