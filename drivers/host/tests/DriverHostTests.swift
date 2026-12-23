// SPDX-License-Identifier: BSD-3-Clause

// What a driver host takes from its device's grants and what it does when its
// supplies end (D170, D173): the info word of each interrupt by its index, a
// host's interrupts asked for by index, and the steps a driver adds to run
// before the host exits.

import DriverHost
import Sys
import Testing

private let modes: [Interrupt.Mode] = [.default, .edgeLow, .edgeHigh, .levelLow, .levelHigh]

@Test func theFirstInterruptKeepsItsInfoWordAndLaterOnesNameTheirIndex() {
  for mode in modes {
    // A host that asks for one interrupt is granted what it always was.
    #expect(DeviceHandle.interrupt(index: 0, mode) == DeviceHandle.interrupt(mode))
  }
  // Index 2 (panthor's GPU line) at level-high is not index 1's, nor index 0's.
  let words = [DeviceHandle.interrupt(index: 0, .levelHigh), DeviceHandle.interrupt(index: 1, .levelHigh),
               DeviceHandle.interrupt(index: 2, .levelHigh)]
  #expect(Set(words).count == 3)
  // Three same-mode lines are told apart, in any mode.
  for mode in modes {
    var seen: Set<UInt32> = []
    for index in 0..<DeviceHandle.interruptLimit { seen.insert(DeviceHandle.interrupt(index: index, mode)) }
    #expect(seen.count == DeviceHandle.interruptLimit)
  }
}

@Test func anInterruptsArgumentParsesBackToItsIndexAndMode() {
  for index in 0..<DeviceHandle.interruptLimit {
    for mode in modes {
      let info = DeviceHandle.interrupt(index: index, mode)
      let argument = info >> 16
      let parsed = DeviceHandle.parseInterrupt(argument: argument)
      #expect(parsed?.index == index)
      #expect(parsed?.mode == mode)
    }
  }
  // Nothing else is an interrupt.
  #expect(DeviceHandle.parseInterrupt(argument: DeviceHandle.dmaBTI) == nil)
  #expect(DeviceHandle.parseInterrupt(argument: DeviceHandle.bar(3) >> 16) == nil)
  #expect(DeviceHandle.parseInterrupt(argument: DeviceHandle.indexedInterruptBase + 0x100) == nil)
  #expect(DeviceHandle.parseInterrupt(argument: DeviceHandle.indexedInterruptBase + 1) == nil)  // mode 1 is none
}

@Test func theStepsRunOnceLastAddedFirst() {
  let ending = HostShutdown()
  final class Log: @unchecked Sendable {
    let lock = Lock()
    var names: [String] = []
  }
  let log = Log()
  ending.add("a") { log.lock.withLock { log.names.append("a") } }
  ending.add("b") { log.lock.withLock { log.names.append("b") } }
  #expect(ending.names == ["b", "a"])
  #expect(ending.run() == ["b", "a"])
  #expect(log.names == ["b", "a"])
  // The end is one end: a second run does nothing.
  #expect(ending.run().isEmpty)
  #expect(log.names == ["b", "a"])
}

/// A step that says it left the device running is told of, and the others still run.
@Test func aStepThatDidntStopTheDeviceIsToldOf() {
  let ending = HostShutdown()
  ending.add("b") {}
  ending.addStop("a") { false }
  #expect(!ending.failed)
  #expect(ending.run() == ["a", "b"])
  #expect(ending.failed)
  let well = HostShutdown()
  well.addStop("a") { true }
  well.run()
  #expect(!well.failed)
}

@Test func aHostWithNoStepsEndsWithNoneRun() {
  #expect(HostShutdown().run().isEmpty)
}

/// The bus manager's description of a function reads back as it was
/// written, among a program's other names.
@Test func aGrantedFunctionReadsBack() {
  var f = GrantedFunction(requester: 0x1_0208, vendor: 0x1AF4, device: 0x1042, classCode: 0x01_80_00)
  f.bars = [GrantedFunction.Window(bar: 1, base: 0x1000_0000, size: 0x1000),
            GrantedFunction.Window(bar: 4, base: 0x80_0000_0000, size: 0x4000)]
  f.interrupt = .message(msix: true, vectors: 1, core: 3)
  #expect(f.text == "pci 10208 id 1af4:1042 18000 bar 1 10000000 1000 bar 4 8000000000 4000 msix 1 3")
  #expect(f.place == "02:1.0")
  var g = GrantedFunction(requester: 0x18, vendor: 0x10EC, device: 0x8126, classCode: 0x02_00_00)
  g.interrupt = .wired(number: 38, refusal: 7)
  let all = GrantedFunction.all(["/dev", f.text, "framebuffer 0 0 1 1 1 bgr", g.text])
  f.index = 1
  g.index = 3
  #expect(all == [f, g])
}

/// A platform device: its ranges, and an interrupt for each `wired`.
@Test func aPlatformDeviceIsDescribedTheSameWay() {
  var f = GrantedFunction(path: "\\_SB_.HDA_", hid: "CIXH6020")
  f.bars = [.init(bar: 0, base: 0x70C_0000, size: 0x1_0000), .init(bar: 6, base: 0x7_0000, size: 0x100)]
  f.interrupt = .wired(number: 268, refusal: 0)
  f.more = [269, 270]
  #expect(f.text == "acpi \\_SB_.HDA_ CIXH6020 bar 0 70c0000 10000 bar 6 70000 100 wired 268 0 wired 269 0 wired 270 0")
  #expect(GrantedFunction(text: f.text) == f)
  #expect(GrantedFunction(text: "acpi \\_SB_.X -")?.hid == [] && GrantedFunction(text: "acpi \\_SB_.X") == nil)
}

/// A line that is cut short, or isn't a function's, is none.
@Test(arguments: ["", "pci", "pci 8", "pci 8 id 1af4 18000", "pci 8 id 1af4:1042", "pci 8 id 1af4:1042 18000 bar 1 10",
                  "pci 8 id 1af4:1042 18000 bar 6 0 1000", "pci 8 id 1af4:1042 18000 msix 1", "pcix 8 id 1af4:1042 18000"])
func aBadDescriptionIsNoFunction(_ text: String) { #expect(GrantedFunction(text: text) == nil) }
