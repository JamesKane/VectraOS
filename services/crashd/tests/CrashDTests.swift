// SPDX-License-Identifier: BSD-3-Clause

// crashd's records and bounds (D191): the text a crash leaves, where an
// address is, how the frame chain is walked, and what a storm of crashes
// is allowed to cost.

import CrashD
import CrashLog
import Notices
import Testing

private let objects = [
  CrashObject(base: 0x40_0000, size: 0x2000, permissions: "r-x", offset: 0, name: "bin/victim"),
  CrashObject(base: 0x7000_0000, size: 0x10000, permissions: "r-x", offset: 0x1000, name: "lib/libc.so"),
]

private func record(_ previous: UInt64, _ ret: UInt64) -> [UInt8] {
  (0..<8).map { UInt8(truncatingIfNeeded: previous >> UInt64(8 * $0)) }
    + (0..<8).map { UInt8(truncatingIfNeeded: ret >> UInt64(8 * $0)) }
}

@Suite("crashd records")
struct CrashFileTests {
  @Test func locatesAnAddressInItsObject() {
    #expect(CrashFile.locate(0x40_0123, objects) == "bin/victim+0x123")
    #expect(CrashFile.locate(0x7000_0010, objects) == "lib/libc.so+0x1010")
    #expect(CrashFile.locate(0x50_0000, objects) == "0x500000")
    #expect(CrashFile.locate(0x40_2000, objects) == "0x402000", "one past the end isn't in it")
  }

  @Test func aCrashHasTheSamePlaceWhereverTheProgramWasLoaded() {
    let moved = objects.map { CrashObject(base: $0.base + 0x1000_0000, size: $0.size, permissions: $0.permissions,
                                          offset: $0.offset, name: $0.name) }
    #expect(CrashFile.relative(0x40_0123, objects) == 0x123)
    #expect(CrashFile.relative(0x1040_0123, moved) == 0x123)
    #expect(CrashFile.relative(0x7000_0010, objects) == 0x1010, "the object's offset in its file is added")
    #expect(CrashFile.relative(0x20, objects) == 0x20, "outside every object, the address itself")
  }

  @Test func walksTheFrameChainAndStops() {
    var memory: [UInt64: [UInt8]] = [:]
    memory[0x1000] = record(0x1100, 0x40_0200)
    memory[0x1100] = record(0x1200, 0x40_0300)
    memory[0x1200] = record(0, 0)
    let frames = CrashFile.backtrace(pc: 0x40_0100, fp: 0x1000, record: 0) { a, _ in memory[a] }
    #expect(frames == [0x40_0100, 0x40_0200, 0x40_0300])
    // A frame pointer that goes back down ends the walk, as does an unreadable one.
    memory[0x1100] = record(0x0800, 0x40_0300)
    #expect(CrashFile.backtrace(pc: 1, fp: 0x1000, record: 0) { a, _ in memory[a] } == [1, 0x40_0200, 0x40_0300])
    #expect(CrashFile.backtrace(pc: 1, fp: 0x3000, record: 0) { a, _ in memory[a] } == [1])
    #expect(CrashFile.backtrace(pc: 1, fp: 0x1001, record: 0) { a, _ in memory[a] } == [1], "unaligned")
    // rv64 keeps its record below the frame pointer.
    memory[0x0ff0] = record(0x1100, 0x40_0400)
    memory[0x10f0] = record(0, 0)
    #expect(CrashFile.backtrace(pc: 2, fp: 0x1000, record: -16) { a, _ in memory[a] } == [2, 0x40_0400])
    // The limit holds even for a chain that always goes up.
    let endless = CrashFile.backtrace(pc: 1, fp: 0x1000, record: 0, limit: 5) { a, _ in record(a + 16, 0x99) }
    #expect(endless.count == 5)
  }

  @Test func aLeafFunctionsCallerComesFromTheLinkRegister() {
    var memory: [UInt64: [UInt8]] = [:]
    memory[0x1000] = record(0x1100, 0x40_0200)
    memory[0x1100] = record(0, 0)
    // The faulting function saved no frame record: its caller is only in lr.
    #expect(CrashFile.backtrace(pc: 0x40_0100, fp: 0x1000, link: 0x40_0150, record: 0) { a, _ in memory[a] }
              == [0x40_0100, 0x40_0150, 0x40_0200])
    // One that did: lr is the chain's first return address, so it isn't twice.
    #expect(CrashFile.backtrace(pc: 0x40_0100, fp: 0x1000, link: 0x40_0200, record: 0) { a, _ in memory[a] }
              == [0x40_0100, 0x40_0200])
    #expect(CrashFile.backtrace(pc: 0x40_0100, fp: 0, link: 0x40_0150, record: 0) { a, _ in memory[a] }
              == [0x40_0100, 0x40_0150], "with no frame chain, lr alone")
  }

  @Test func theNoticeIsOneNoticesAccepts() throws {
    let line = CrashFile.noticeLine(title: "crash-victim crashed", body: "fatal-page-fault at 0x400123; record 7", lamp: "fail")
    var board = NoticeBoard()
    let n = try board.post(line, app: "crashd", now: 0)
    #expect(n.title == "crash-victim crashed" && n.body == "fatal-page-fault at 0x400123; record 7" && n.lamp == .fail)
    // A quote in a program's name can't end the title early, and the longest are cut.
    let odd = CrashFile.noticeLine(title: String(repeating: "x\"y", count: 60), body: String(repeating: "b", count: 900), lamp: "fail")
    let m = try board.post(odd, app: "crashd", now: 0)
    #expect(m.title.utf8.count == 80 && m.body.utf8.count == 400)
  }

  @Test func namesRegistersPerArchitecture() {
    let arm = CrashFile.registers(Array(0..<35), arch: CrashLog.Arch.arm64)
    #expect(arm.count == 35 && arm[0].0 == "x0" && arm[30].0 == "lr" && arm[32].0 == "pc" && arm[32].1 == 32)
    let x86 = CrashFile.registers(Array(0..<20), arch: CrashLog.Arch.amd64)
    #expect(x86[16].0 == "rip" && x86[7].0 == "rsp")
    let rv = CrashFile.registers(Array(0..<32), arch: CrashLog.Arch.rv64)
    #expect(rv[0].0 == "pc" && rv[2].0 == "sp" && rv[8].0 == "s0")
    #expect(CrashFile.anchors(arch: CrashLog.Arch.arm64).pc == 32 && CrashFile.anchors(arch: CrashLog.Arch.rv64).record == -16)
  }

  @Test func rendersAUserCrash() {
    let crash = UserCrash(program: "victim", pid: 42, tid: 43, time: 1_700_000_000, exception: "fatal-page-fault",
                          address: 0x10, pc: 0x40_0123, sp: 0x7fff_0000,
                          threads: [(43, [("pc", 0x40_0123), ("sp", 0x7fff_0000)])],
                          backtrace: [0x40_0123, 0x40_0200], objects: objects)
    let lines = CrashFile.render(crash).split(separator: "\n").map(String.init)
    #expect(lines[0] == "crash=user pid=42 tid=43 program=victim time=1700000000 exception=fatal-page-fault address=0x10 pc=0x400123 sp=0x7fff0000 count=1")
    #expect(lines.contains("thread 43 (faulted)"))
    #expect(lines.contains("pc=0x400123 sp=0x7fff0000"))
    #expect(lines.contains("0 0x400123 bin/victim+0x123"))
    #expect(lines.contains("1 0x400200 bin/victim+0x200"))
    #expect(lines.contains("0x400000 0x2000 r-x 0x0 bin/victim"))
  }

  @Test func rendersAPanicRecordFromItsBytes() throws {
    let base = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 16)
    defer { base.deallocate() }
    var w = CrashLogWriter(base: base, capacity: 4096, previous: nil, cpu: 1, time: 5_000_000_000, imageBase: 0x1000,
                           linkBase: 0x2000, arch: CrashLog.Arch.arm64)
    w.begin(CrashLog.Tag.message)
    for b in "kernel stack overflow".utf8 { w.append(b) }
    w.begin(CrashLog.Tag.backtrace)
    for b in "0x1234\n".utf8 { w.append(b) }
    w.begin(CrashLog.Tag.log)
    for b in "last line\n".utf8 { w.append(b) }
    w.finish()
    let bytes = RawSpan(_unsafeStart: base, byteCount: 4096)
    let rendered = CrashFile.renderPanic(bytes, time: 99)
    let out = try #require(rendered)
    #expect(out.message == "kernel stack overflow")
    let lines = out.text.split(separator: "\n").map(String.init)
    #expect(lines[0] == "crash=kernel arch=arm64 sequence=1 overwritten=0 cpu=1 uptime_ms=5000 published=99 image=0x1000 link=0x2000 message=kernel_stack_overflow")
    #expect(lines.contains("[backtrace]") && lines.contains("0x1234") && lines.contains("[log]") && lines.contains("last line"))
    base.storeBytes(of: 0, toByteOffset: 0, as: UInt64.self)
    let gone = CrashFile.renderPanic(bytes, time: 0)
    #expect(gone == nil)
  }
}

@Suite("crashd bounds")
struct CrashPolicyTests {
  let cause = CrashCause(program: "victim", exception: "fatal-page-fault", pc: 0x400123)

  @Test func theSameCrashMergesWithinTheWindow() {
    var book = CrashBook()
    #expect(book.note(cause, time: 100, size: 1000) == .new(number: 1, evict: []))
    #expect(book.note(cause, time: 103, size: 1000) == .merge(number: 1, count: 2))
    #expect(book.note(cause, time: 112, size: 1000) == .merge(number: 1, count: 3), "the window moves with each")
    #expect(book.note(cause, time: 123, size: 1000) == .new(number: 2, evict: []), "past it, a new record")
    let other = CrashCause(program: "victim", exception: "fatal-page-fault", pc: 0x400124)
    #expect(book.note(other, time: 123, size: 10) == .new(number: 3, evict: []))
    #expect(book.entries.count == 3)
  }

  @Test func recordsAreBoundedByCountAndBytes() {
    var book = CrashBook()
    book.policy.maxRecords = 4
    book.policy.maxBytes = 3000
    var evicted: [Int] = []
    for i in 0..<20 {
      if case .new(_, let evict) = book.note(CrashCause(program: "p\(i)", exception: "e", pc: 0), time: Int64(i), size: 1000) {
        evicted += evict
      }
      #expect(book.entries.count <= 4 && book.bytes <= 3000)
    }
    #expect(book.entries.map { $0.number } == [18, 19, 20])
    #expect(evicted == Array(1...17), "the oldest go first")
  }

  @Test func aKernelRecordNeverMerges() {
    var book = CrashBook()
    #expect(book.note(nil, time: 1, size: 10) == .new(number: 1, evict: []))
    #expect(book.note(nil, time: 1, size: 10) == .new(number: 2, evict: []))
  }

  @Test func holdsAreLimited() {
    let book = CrashBook()
    #expect(book.mayHold(0) && book.mayHold(3) && !book.mayHold(4))
  }

  @Test func numbersContinueFromWhatIsOnTheVolume() {
    var book = CrashBook(existing: [.init(number: 7, cause: nil, time: 0, size: 5), .init(number: 3, cause: nil, time: 0, size: 5)])
    #expect(book.note(nil, time: 1, size: 1) == .new(number: 8, evict: []))
  }
}

@Test func anExternalAbortIsToldFromAPageFault() {
  // An SError, and a data and an instruction abort a device refused.
  for syndrome: UInt64 in [0x2F << 26 | 1 << 25, 0x24 << 26 | 0x10, 0x20 << 26 | 0x10, 0x24 << 26 | 0x17] {
    #expect(CrashFile.isExternalAbort(syndrome: syndrome))
  }
  // A translation fault, a permission fault, an alignment fault, a breakpoint.
  for syndrome: UInt64 in [0x24 << 26 | 0x07, 0x24 << 26 | 0x0F, 0x24 << 26 | 0x21, 0x3C << 26 | 0x10] {
    #expect(!CrashFile.isExternalAbort(syndrome: syndrome))
  }
}
