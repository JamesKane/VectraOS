// SPDX-License-Identifier: BSD-3-Clause

import DevMgr
import Testing

@Suite struct StreamTests {
  static func driver(_ lines: String) throws -> DriverManifest {
    try DriverIndex(text: "driver d\nclass test\nmatch acpi TEST0001\n" + lines, file: "t").drivers[0]
  }

  @Test func aRecordSaysWhatItsStreamReaches() throws {
    #expect(StreamReach.of(try Self.driver("")) == .none)
    #expect(StreamReach.of(try Self.driver("own-mmu\n")) == .all)
    #expect(StreamReach.of(try Self.driver("dma-bits 64\n")) == .all)
    let hda = DMAWindow(base: 0xD0C0_0000, size: 0x20_0000, busBase: 0x40C0_0000)
    #expect(StreamReach.of(try Self.driver("dma-window 0xD0C00000 0x200000 0x40C00000\n")) == .window(hda))
    #expect(StreamReach.of(try Self.driver("dma-bits 32\n")) == .window(DMAWindow(base: 0, size: 1 << 32, busBase: 0)))
    // The width bounds the device's own addresses, not the CPU's.
    #expect(StreamReach.of(try Self.driver("dma-bits 31\ndma-window 0x80000000 0x100000000 0\n"))
      == .window(DMAWindow(base: 0x8000_0000, size: 0x8000_0000, busBase: 0)))
    #expect(StreamReach.of(try Self.driver("dma-bits 30\ndma-window 0xD0C00000 0x200000 0x40C00000\n")) == .none)
    // Its own page tables take a width too: the memory they can name.
    #expect(StreamReach.of(try Self.driver("own-mmu\ndma-bits 40\n")) == .window(DMAWindow(base: 0, size: 1 << 40, busBase: 0)))
    #expect(StreamReach.window(hda).note == "0xd0c00000+0x200000 at 0x40c00000")
  }

  /// devmgr stops the device after the windows went: the Stream goes at once.
  @Test func aStoppedDevicesStreamIsLetGo() {
    var k = KeptStreams()
    #expect(k.ended("a", lease: 1, stopped: true) == [1] && k.count("a") == 0)
  }

  /// One it can't stop keeps every ended host's until an instance is ready.
  @Test func anotherIsKeptUntilTheNextHostIsReady() {
    var k = KeptStreams()
    #expect(k.ended("a", lease: 1, stopped: false).isEmpty && k.ended("b", lease: 2, stopped: false).isEmpty)
    #expect(k.ended("a", lease: 3, stopped: false).isEmpty && k.count("a") == 2)  // it ended before it was ready
    #expect(k.ready("a") == [1, 3] && k.count("a") == 0 && k.count("b") == 1)
    #expect(k.ready("a").isEmpty)
    #expect(k.ended("b", lease: 4, stopped: true) == [2, 4])  // a stop at last: the earlier ones' too
  }

  @Test func aStatusSaysThatItsDriverFailed() {
    #expect(DriverManifest.failed("FAILED: status 5\n") && DriverManifest.failed("mac 1\nedu 1.0 FFAILED\n"))
    #expect(!DriverManifest.failed("requests 3 failures 0\nFAIL ED\n") && !DriverManifest.failed("") && !DriverManifest.failed("FAILE"))
  }
}
