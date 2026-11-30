// SPDX-License-Identifier: BSD-3-Clause

// The Sky1's audio clock and reset unit (sky1-audio 01) against a model
// of its words: a gate bit shared by two outputs runs while either is
// wanted; outputs without a gate change nothing; resets are active low
// and change their bit alone; the command grammar.

import Sky1Audss
import Testing

final class ModelAudss: AudssWindow {
  var words: [Int: UInt32] = [:]
  var writes: [(Int, UInt32)] = []
  func load32(_ offset: Int) -> UInt32 { words[offset] ?? 0 }
  func store32(_ offset: Int, _ value: UInt32) {
    words[offset] = value
    writes.append((offset, value))
  }
}

@Test func theHDAsTwoClocksShareOneGateBit() throws {
  let m = ModelAudss()
  m.words[AudssRegister.clockGate] = 1 << 3  // I2S3 left running by firmware
  let u = Audss(m)
  try u.run(.clock(7, on: true))
  #expect(m.words[AudssRegister.clockGate] == 1 << 3 | 1 << 14)
  try u.run(.clock(8, on: true))
  #expect(m.writes.count == 1)  // the bit was already set: nothing written
  try u.run(.clock(7, on: false))
  #expect(m.words[AudssRegister.clockGate] == 1 << 3 | 1 << 14)  // 8 still wants it
  try u.run(.clock(8, on: false))
  #expect(m.words[AudssRegister.clockGate] == 1 << 3)
  #expect(u.wantedLine == "wanted none\n")
}

@Test func outputsWithoutAGateAndUnknownOnesAreToldApart() throws {
  let m = ModelAudss()
  let u = Audss(m)
  try u.run(.clock(0, on: true))  // the fixed ÷2: no gate
  #expect(m.writes.isEmpty && u.wantedLine == "wanted 0\n")
  try u.run(.clock(3, on: true))  // the DSP core: INFO_HIFI0 bit 0
  #expect(m.words[AudssRegister.infoHifi0] == 1)
  try u.run(.clock(38, on: true))  // MCLK2
  #expect(m.words[AudssRegister.masterClock] == 1 << 2)
  #expect(throws: AudssError.noSuchClock) { try u.run(.clock(41, on: true)) }
  #expect(AudssClock.gate(29)! == (AudssRegister.clockGate, 3) && AudssClock.gate(19)! == (AudssRegister.clockGate, 3))
}

@Test func resetsAreActiveLowAndChangeTheirBitAlone() throws {
  let m = ModelAudss()
  m.words[AudssRegister.softwareReset] = 0x8000  // the DMA-350 out of reset
  let u = Audss(m)
  var waited: [UInt32] = []
  u.wait = { waited.append($0) }
  try u.run(.reset(14, .pulse(20)))
  #expect(m.writes.map { $0.1 } == [0xC000])  // held already: only the release is written
  #expect(m.words[AudssRegister.softwareReset] == 0xC000 && waited == [20, 20])
  try u.run(.reset(14, .assert))
  #expect(m.words[AudssRegister.softwareReset] == 0x8000)
  try u.run(.reset(14, .deassert))
  #expect(m.words[AudssRegister.softwareReset] == 0xC000)
  #expect(throws: AudssError.noSuchReset) { try u.run(.reset(16, .assert)) }
}

@Test func commandsAreReadAsTheirLines() {
  #expect(AudssCommand.parse("clock 7 on\n") == .clock(7, on: true))
  #expect(AudssCommand.parse("clock 0x24 off") == .clock(36, on: false))
  #expect(AudssCommand.parse("reset 14 pulse 20") == .reset(14, .pulse(20)))
  #expect(AudssCommand.parse("reset 14 deassert") == .reset(14, .deassert))
  #expect(AudssCommand.parse("reset 14 pulse 100001") == nil)
  #expect(AudssCommand.parse("clock 7") == nil)
  #expect(AudssCommand.parse("clock seven on") == nil)
  #expect(AudssCommand.parse("gate 7 on") == nil)
}
