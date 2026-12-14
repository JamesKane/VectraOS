// SPDX-License-Identifier: BSD-3-Clause

// The installer's plan (install(8), D192) on disks of other systems: where
// it makes the partitions, and what it refuses (no free space, a gap too
// small, a partition named taisce already, an ESP that isn't one or is too
// small), from the table alone.

import Node
import InstallPlan
@testable import Sd
import Testing

private let basic = GPT.guid("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")!
private let ufs = GPT.guid("516e7cb6-6ecf-11d6-8ff8-00022d09712b")!

private func mib(_ n: UInt64, _ sectorSize: Int = 512) -> UInt64 { n << 20 / UInt64(sectorSize) }

private func apply(_ writes: [(offset: UInt64, bytes: [UInt8])], to image: inout [UInt8]) {
  for w in writes { image.replaceSubrange(Int(w.offset)..<(Int(w.offset) + w.bytes.count), with: w.bytes) }
}

/// The table of a disk of `size` MiB that holds `parts` (name, MiB, type).
private func disk(_ size: UInt64, _ parts: [(String, UInt64, [UInt8])], sectorSize: Int = 512) throws -> GPT.Table {
  let sectors = size << 20 / UInt64(sectorSize)
  var image = [UInt8](repeating: 0, count: Int(sectors) * sectorSize)
  var n: UInt8 = 0
  apply(try GPT.table(parts.map { GPT.Partition(name: $0.0, sectors: mib($0.1, sectorSize), type: $0.2) },
                      sectors: sectors, sectorSize: sectorSize) {
    n += 1
    return [UInt8](repeating: n, count: 16)
  }, to: &image)
  return GPT.Table.read(sectorSize: sectorSize, sectors: sectors) { sector, count in
    let at = Int(sector) * sectorSize
    return at + count * sectorSize <= image.count ? Array(image[at..<(at + count * sectorSize)]) : nil
  }!
}

private func guids() -> () -> [UInt8] {
  var n: UInt8 = 100
  return { n += 1; return [UInt8](repeating: n, count: 16) }
}

private let payload: UInt64 = 40 << 20

private func plan(_ t: GPT.Table, _ args: [String] = [], payload: UInt64 = payload) throws(InstallFailure) -> Plan {
  try Plan.make(table: t, disk: "/dev/sdN0", options: Options.parse(args), payload: payload)
}

/// What the plan refuses with, or nil if it made one.
private func refusal(_ t: GPT.Table, _ args: [String] = [], payload: UInt64 = payload) -> String? {
  do { _ = try plan(t, args, payload: payload) } catch { return error.text }
  return nil
}

private func has(_ text: String?, _ part: String) -> Bool {
  guard let text else { return false }
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}


@Suite("the installer's plan")
struct PlanTests {
  /// Another system's disk: an ESP of 64 MiB, a root of 512 MiB, and the
  /// rest of its 2 GiB free.
  func other() throws -> GPT.Table {
    try disk(2048, [("EFI System", 64, GPT.efiType), ("freebsd-ufs", 512, ufs)])
  }

  @Test func newEspAndTaisceInFreeSpace() throws {
    var t = try other()
    let before = t.used
    // Its ESP, 64 MiB, holds 40 MiB of files: with no word, the plan uses it.
    #expect(try plan(t).esp == .existing(before[0]))
    let p = try plan(t, ["--esp", "new"])
    guard case .made(let name, let sectors) = p.esp else { Issue.record("not a new ESP"); return }
    #expect(name == "vectraos-esp")
    // 40 MiB of files: two copies and 64 MiB is 144 MiB, over the 128 MiB an ESP has at least.
    #expect(sectors == mib(144))
    #expect(p.taisceSectors == nil)
    let (esp, taisce) = try p.apply(&t, guid: guids())
    #expect(esp.type == GPT.efiType && esp.name == "vectraos-esp" && esp.sectors == mib(144))
    #expect(taisce.type == GPT.taisceType && taisce.name == "taisce")
    // After the other system's partitions, not overlapping them or each other, which are as they were.
    #expect(esp.first > before[1].last)
    #expect(taisce.first > esp.last)
    #expect(GPT.same(Array(t.used.prefix(2)), before))
    // The rest of the disk's free space, less the ESP.
    #expect(t.free().isEmpty)
    #expect(taisce.sectors > mib(1300))
  }

  @Test func existingEspKeptAndOnlyTaisceMade() throws {
    var t = try disk(1024, [("EFI System", 128, GPT.efiType), ("freebsd-ufs", 256, ufs)])
    let esp0 = t.used[0]
    let p = try plan(t, ["--esp", "EFI System", "--taisce", "200M"])
    #expect(p.esp == .existing(esp0))
    let (esp, taisce) = try p.apply(&t, guid: guids())
    #expect(esp == esp0)
    #expect(taisce.sectors == mib(200))
    #expect(t.used.count == 3)
    #expect(t.used[0] == esp0)
    // By number, too.
    let fresh = try disk(1024, [("EFI System", 128, GPT.efiType), ("freebsd-ufs", 256, ufs)])
    #expect(try plan(fresh, ["--esp", "#1"]).esp == .existing(esp0))
  }

  @Test func noEspMeansANewOne() throws {
    let t = try disk(1024, [("data", 256, basic)])
    guard case .made = try plan(t).esp else { Issue.record("no new ESP"); return }
    #expect(has(refusal(t, ["--esp", "#1"]), "not an EFI system partition"))
  }

  @Test func refusals() throws {
    // No free space at all: the partitions fill the disk.
    let full = try disk(256, [("a", 100, basic), ("b", 154, ufs)])
    #expect(has(refusal(full), "no free space"))
    // A gap, but not for an ESP of the default size; or for a Taisce volume once an ESP of 100 MiB takes its room.
    let small = try disk(400, [("a", 128, basic), ("b", 120, ufs)])
    let tight = try disk(300, [("a", 128, basic), ("b", 120, ufs)])
    #expect(has(refusal(tight, ["--esp", "new"]), "no free space of"))
    #expect(has(refusal(small, ["--esp", "new"]), "Taisce volume"))
    #expect(has(refusal(small, ["--esp", "new", "--esp-size", "100M"]), "Taisce volume"))
    #expect(refusal(small, ["--esp", "new", "--esp-size", "80M"]) == nil)
    // A 58 MiB gap beside an ESP is under the 64 MiB Taisce needs.
    let gap = try disk(300, [("esp", 100, GPT.efiType), ("b", 140, ufs)])
    #expect(has(refusal(gap), "largest free run left is"))
    // Taisce wanted bigger than any run, and under the minimum.
    let t = try other()
    #expect(has(refusal(t, ["--taisce", "100G"]), "no free space of"))
    #expect(has(refusal(t, ["--taisce", "32M"]), "under"))
    #expect(refusal(t, ["--taisce", "64M"]) == nil)
  }

  @Test func aTaisceAlreadyThere() throws {
    let t = try disk(1024, [("EFI System", 64, GPT.efiType), ("taisce", 256, GPT.taisceType)])
    #expect(has(refusal(t), "'taisce' already"))
  }

  @Test func aTaisceKept() throws {
    // The board's: an ESP of another system's, a Taisce partition of the dev volume's, and free space after them.
    var t = try disk(2048, [("EFI System", 64, GPT.efiType), ("taisce", 256, GPT.taisceType)])
    let taisce0 = t.used[1]
    let p = try plan(t, ["--esp", "new", "--taisce", "keep"])
    #expect(p.keepTaisce == taisce0)
    #expect(p.changesTable)
    let (esp, taisce) = try p.apply(&t, guid: guids())
    #expect(taisce == taisce0)
    #expect(esp.name == "vectraos-esp")
    // The partition that was there is as it was, and the only one made is the ESP.
    #expect(t.used.count == 3 && t.used[1] == taisce0)
    #expect(has(p.lines(sectorSize: 512)[1], "keep the partition 'taisce' (part 2, 256M)"))
    // Beside an ESP that is there, the table needs no change at all, and so no free space.
    let full = try disk(256, [("EFI System", 128, GPT.efiType), ("taisce", 126, GPT.taisceType)])
    #expect(full.free().isEmpty)
    let q = try plan(full, ["--taisce", "keep"])
    #expect(!q.changesTable)
    var same = full
    let (_, kept) = try q.apply(&same, guid: guids())
    #expect(same == full && kept == full.used[1])
    // A new ESP does need it.
    #expect(has(refusal(full, ["--taisce", "keep", "--esp", "new"]), "no free space"))
    // Kept only if there, and Taisce's.
    #expect(has(refusal(try other(), ["--taisce", "keep"]), "no 'taisce' partition of Taisce's type to keep"))
    let wrong = try disk(1024, [("EFI System", 64, GPT.efiType), ("taisce", 64, basic)])
    #expect(has(refusal(wrong, ["--taisce", "keep"]), "of Taisce's type to keep"))
    // Without keep it is in the way, and says how to keep it.
    #expect(has(refusal(t), "--taisce keep uses it"))
  }

  @Test func espChoices() throws {
    let t = try disk(2048, [("EFI System", 64, GPT.efiType), ("data", 64, basic), ("EFI Two", 16, GPT.efiType)])
    // Two ESPs: one must be named.
    #expect(has(refusal(t), "2 EFI system partitions"))
    #expect(has(refusal(t, ["--esp", "data"]), "not an EFI system partition"))
    #expect(has(refusal(t, ["--esp", "nothing"]), "no partition 'nothing'"))
    // Too small for the files: 16 MiB against 40 MiB.
    #expect(has(refusal(t, ["--esp", "EFI Two"]), "too small"))
    #expect(has(refusal(t, ["--esp", "#3"]), "too small"))
    // 64 MiB holds 40 MiB and the slack.
    #expect(refusal(t, ["--esp", "#1"]) == nil)
    // More files than that.
    #expect(has(refusal(t, ["--esp", "#1"], payload: 62 << 20), "too small"))
    // A new ESP too small for the files.
    #expect(has(refusal(t, ["--esp", "new", "--esp-size", "32M"]), "can't hold"))
  }

  @Test func theEspNameIsFreshAndSectorsFit() throws {
    let t = try disk(2048, [("vectraos-esp", 64, basic)])
    guard case .made(let name, _) = try plan(t).esp else { Issue.record("not made"); return }
    #expect(name == "vectraos-esp2")
    // 4096-byte sectors: the same sizes in bytes.
    var big = try disk(2048, [("EFI System", 64, GPT.efiType)], sectorSize: 4096)
    let p = try Plan.make(table: big, disk: "d", options: Options.parse(["--taisce", "256M"]), payload: payload)
    let (_, taisce) = try p.apply(&big, guid: guids())
    #expect(taisce.sectors * 4096 == 256 << 20)
    #expect(taisce.first % (GPT.alignment / 4096) == 0)
  }

  @Test func descriptions() throws {
    let t = try other()
    let lines = try plan(t, ["--esp", "new", "--taisce", "1G"]).lines(sectorSize: 512)
    #expect(lines.count == 2)
    #expect(has(lines[0], "make an ESP 'vectraos-esp' of 144M"))
    #expect(has(lines[1], "'taisce' of 1G"))
    #expect(has(try plan(t).lines(sectorSize: 512)[0], "use the ESP 'EFI System'"))
  }
}

@Suite("the installer's options")
struct OptionTests {
  @Test func parsing() throws {
    let o = try Options.parse(["--disk", "/dev/sdN0", "--esp", "new", "--esp-size", "256M", "--taisce", "64G", "--place", "last",
                               "--stick", "/dev/sdU0", "--yes"])
    #expect(o.disk == "/dev/sdN0" && o.esp == .made && o.espSize == 256 << 20 && o.taisce == 64 << 30)
    #expect(o.place == "last" && o.stick == "/dev/sdU0" && o.yes)
    #expect(try Options.parse(["--esp", "EFI System"]).esp == .existing("EFI System"))
    #expect(try Options.parse(["--taisce", "rest"]).taisce == nil)
    #expect(try Options.parse(["--taisce", "keep"]).keepTaisce)
    // The last word on Taisce is the one.
    #expect(try Options.parse(["--taisce", "keep", "--taisce", "1G"]).keepTaisce == false)
    #expect(try Options.parse(["--taisce", "1G", "--taisce", "keep"]).taisce == nil)
    #expect(try Options.parse([]) == Options())
  }

  @Test func theSticksAnswersFillWhatTheLineLeaves() throws {
    let line = try Options.parse(["--place", "first", "--taisce", "1G"])
    let file = try Options.parse(Options.words(Array("--disk /dev/sdN0 --esp new\n--place last\t--yes\r\n".utf8)))
    #expect(file.disk == "/dev/sdN0" && file.esp == .made && file.place == "last" && file.yes)
    let both = line.filling(from: file)
    // The line wins; the file gives the rest, `--yes` included.
    #expect(both.place == "first" && both.taisce == 1 << 30)
    #expect(both.disk == "/dev/sdN0" && both.esp == .made && both.yes)
    // Nothing on the line and nothing in the file is nothing.
    #expect(Options().filling(from: Options()) == Options())
    #expect(Options.words(Array("  \n".utf8)).isEmpty)
  }

  @Test func refused() {
    func text(_ args: [String]) -> String? {
      do { _ = try Options.parse(args) } catch { return error.text }
      return nil
    }
    #expect(has(text(["--disk"]), "needs a value"))
    #expect(has(text(["--place", "middle"]), "`first` or `last`"))
    #expect(has(text(["--taisce", "lots"]), "not a size"))
    #expect(has(text(["--esp-size", "0"]), "not a size"))
    #expect(has(text(["--nonsense"]), "unknown argument"))
    #expect(has(text(["sdN0"]), "unknown argument"))
  }

  /// A new ESP holds two copies of the system's files and a margin, so an update writes the new
  /// beside the old and a later A/B update may keep both (D202).
  @Test func aNewEspHoldsTwoCopiesAndAMargin() throws {
    // The board's desktop: a 145 MB bootfs, a kernel, a loader and a command line.
    let board: UInt64 = 145_313_792 + 5_000_000 + 42_496 + 200
    let size = Plan.espSize(payload: board)
    #expect(size >= 2 * board + Plan.espMargin)
    #expect(size % GPT.alignment == 0)
    // Whole MiB, no more than one MiB over what it is for.
    #expect(size < 2 * board + Plan.espMargin + GPT.alignment)
    // Small systems still get the least an ESP has.
    #expect(Plan.espSize(payload: 1 << 20) == Plan.minEsp)
    // The plan makes it that size, and it is what the partition is.
    let t = try disk(4096, [("EFI System", 64, GPT.efiType), ("freebsd-ufs", 512, ufs)])
    let p = try plan(t, ["--esp", "new"], payload: board)
    guard case .made(_, let sectors) = p.esp else { Issue.record("not a new ESP"); return }
    #expect(sectors * 512 == size)
    // An ESP given by size may be smaller (one copy and the slack), as the person chose.
    #expect(refusal(t, ["--esp", "new", "--esp-size", "160M"], payload: board) == nil)
    #expect(has(refusal(t, ["--esp", "new", "--esp-size", "128M"], payload: board), "can't hold"))
    // Where the free space can't hold two copies, the default is refused, and says so.
    let short = try disk(500, [("EFI System", 64, GPT.efiType), ("freebsd-ufs", 128, ufs)])
    #expect(has(refusal(short, ["--esp", "new"], payload: board), "no free space of"))
  }
}

/// A partition's file is the one `ctl` lists at its sector, or none: never
/// the table's name, which another partition may be served under.
@Test func aPartitionsFileIsTheOneCtlListsAtItsSector() {
  let ctl = "inquiry x\ngeometry 4096 512\nalignment 512 0\npart data 0 4096\npart EFI_System 100 200\n"
    + "part EFI_System2 200 300\n"
  #expect(servedPartitionName(ctl: ctl, first: 200) == "EFI_System2")
  #expect(servedPartitionName(ctl: ctl, first: 100) == "EFI_System")
  #expect(servedPartitionName(ctl: ctl, first: 0) == nil)
  #expect(servedPartitionName(ctl: ctl, first: 300) == nil)
}
