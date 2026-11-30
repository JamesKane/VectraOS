// SPDX-License-Identifier: BSD-3-Clause

// The update's plan (update(8), D202): beside the old where the room allows,
// in place where it doesn't, and the checks the program reads back with.

import Testing
import UpdatePlan

private let MiB: UInt64 = 1 << 20

private func file(_ label: String, _ size: UInt64, old: UInt64?) -> UpdatePlan.File {
  UpdatePlan.File(label: label, path: UpdatePlan.place(label) ?? [label], size: size, old: old)
}

@Suite("the update's plan")
struct UpdatePlanTests {
  /// The board's: a 145 MB bootfs, a kernel, a command line and the loader.
  func board(bootfs: UInt64 = 146 * MiB) -> [UpdatePlan.File] {
    [file("kernel", 5 * MiB, old: 5 * MiB), file("bootfs", bootfs, old: 145 * MiB),
     file("cmdline", 200, old: 190), file("loader", 42_496, old: 42_000)]
  }

  @Test func theRoomOfANewEspHoldsEveryCopyBeside() throws {
    // An ESP the installer made for 150 MiB of files has two copies and a margin: all beside.
    let free: UInt64 = 2 * 150 * MiB + 64 * MiB - 150 * MiB
    let steps = try #require(UpdatePlan.plan(board(), free: free, cluster: 4096, margin: MiB))
    #expect(steps.map(\.way) == [.beside, .beside, .beside, .beside])
    #expect(steps.map(\.file.label) == ["kernel", "bootfs", "cmdline", "loader"])
  }

  @Test func theOldEspOf249MiBWritesTheBootfsInPlace() throws {
    // 249 MiB less the system's files leaves about 95 MiB: the kernel and the small files go beside, the bootfs can't.
    let free = 249 * MiB - 145 * MiB - 5 * MiB - 100_000
    let steps = try #require(UpdatePlan.plan(board(), free: free, cluster: 4096, margin: MiB))
    #expect(steps.map(\.way) == [.beside, .inPlace, .beside, .beside])
  }

  @Test func eachNewCopyTakesItsClustersAndTheMarginIsKept() throws {
    // Two files of 5 clusters' room: the second doesn't fit beside once the first has taken its share.
    let files = [file("kernel", 10_000, old: 10_000), file("bootfs", 10_000, old: 10_000)]
    // 10_000 bytes is 3 clusters of 4096: 12288 each.
    #expect(UpdatePlan.clusters(10_000, of: 4096) == 12288)
    let tight = try #require(UpdatePlan.plan(files, free: 12288 * 2 - 1 + 4096, cluster: 4096, margin: 4096))
    #expect(tight.map(\.way) == [.beside, .inPlace])
    let enough = try #require(UpdatePlan.plan(files, free: 12288 * 2 + 4096, cluster: 4096, margin: 4096))
    #expect(enough.map(\.way) == [.beside, .beside])
    // A margin larger than the free space leaves none.
    let none = try #require(UpdatePlan.plan(files, free: 100, cluster: 4096, margin: 4096))
    #expect(none.map(\.way) == [.inPlace, .inPlace])
  }

  @Test func aFileWithNoOldCopyNeedsRoomBeside() {
    let files = [file("kernel", 1000, old: nil)]
    #expect(UpdatePlan.plan(files, free: 10 * MiB, cluster: 512, margin: 0)?.map(\.way) == [.beside])
    #expect(UpdatePlan.plan(files, free: 100, cluster: 512, margin: 0) == nil)
  }

  @Test func inPlaceOnlyIsAskedFor() throws {
    let steps = try #require(UpdatePlan.plan(board(), free: 10_000 * MiB, cluster: 4096, margin: 0, inPlaceOnly: true))
    #expect(steps.allSatisfy { $0.way == .inPlace })
    // With no old copy to write over, it can't.
    #expect(UpdatePlan.plan([file("kernel", 10, old: nil)], free: MiB, cluster: 512, margin: 0, inPlaceOnly: true) == nil)
  }

  @Test func theFilesPlacesAndNames() {
    #expect(UpdatePlan.place("kernel") == ["croi", "kernel.elf"])
    #expect(UpdatePlan.place("bootfs") == ["croi", "bootfs.img"])
    #expect(UpdatePlan.place("cmdline") == ["croi", "cmdline"])
    #expect(UpdatePlan.place("loader") == ["EFI", "vectra"])
    #expect(UpdatePlan.place("kernel.elf") == nil)
    #expect(Set(UpdatePlan.labels.compactMap(UpdatePlan.place).map { $0.joined(separator: "/") }).count == 4)
    #expect(UpdatePlan.staged("bootfs.img") == "bootfs.img.new" && UpdatePlan.replaced("bootfs.img") == "bootfs.img.old")
    #expect(UpdatePlan.isLoader("BOOTAA64.EFI") && UpdatePlan.isLoader("loader.efi") && !UpdatePlan.isLoader("BOOTAA64.EFI.new"))
    #expect(!UpdatePlan.isLoader("EFI") && !UpdatePlan.isLoader(".efi"))
  }

  @Test func theSumTellsADifferentByteAndALength() {
    func sum(_ pieces: [[UInt8]]) -> UpdatePlan.Sum {
      var s = UpdatePlan.Sum()
      for p in pieces { s.add(p) }
      return s
    }
    let a = sum([[1, 2, 3], [4, 5]])
    #expect(a == sum([[1, 2], [3, 4, 5]]))  // however it is cut
    #expect(a != sum([[1, 2, 3, 4, 6]]))
    #expect(a != sum([[1, 2, 3, 4]]))
    #expect(a.count == 5 && sum([]).count == 0)
  }
}

@Suite("the update's slots")
struct UpdateSlotPlanTests {
  private func slotFile(_ label: String, _ size: UInt64, old: UInt64?, slotB: Bool) -> UpdatePlan.File {
    UpdatePlan.File(label: label, path: UpdatePlan.place(label, slotB: slotB) ?? [label], size: size, old: old)
  }

  @Test func slotAIsTheInstallersLayoutAndSlotBIsBelowCroiB() {
    #expect(UpdatePlan.place("kernel", slotB: false) == ["croi", "kernel.elf"])
    #expect(UpdatePlan.place("bootfs", slotB: false) == ["croi", "bootfs.img"])
    #expect(UpdatePlan.place("cmdline", slotB: false) == ["croi", "cmdline"])
    #expect(UpdatePlan.place("kernel", slotB: true) == ["croi", "b", "kernel.elf"])
    #expect(UpdatePlan.place("bootfs", slotB: true) == ["croi", "b", "bootfs.img"])
    #expect(UpdatePlan.place("cmdline", slotB: true) == ["croi", "b", "cmdline"])
    #expect(UpdatePlan.place("loader", slotB: true) == UpdatePlan.place("loader"), "the loader is shared by both slots")
    #expect(UpdatePlan.place("nothing", slotB: true) == nil)
    #expect(UpdatePlan.slotLabels == ["kernel", "bootfs", "cmdline"])
  }

  @Test func aSecondSlotFitsWhereTheInstallerMadeRoomForTwoCopies() {
    // 150 MiB of files, an ESP of two copies and 64 MiB: after the first copy 214 MiB are free.
    let files = [slotFile("kernel", 5 * MiB, old: nil, slotB: true), slotFile("bootfs", 145 * MiB, old: nil, slotB: true),
                 slotFile("cmdline", 200, old: nil, slotB: true)]
    let room = UpdatePlan.slotRoom(files, free: 214 * MiB, cluster: 4096, margin: MiB)
    #expect(room.fits)
    #expect(room.need == 150 * MiB + 4096)
  }

  @Test func theBoardsOldEspHasNoRoomForASecondBootfs() {
    // The Orange Pi 6 Plus's ESP: 249 MiB, one 145 MB bootfs, a kernel and the loader: about 90 MiB free.
    let files = [slotFile("kernel", 9 * MiB, old: nil, slotB: true), slotFile("bootfs", 145 * MiB, old: nil, slotB: true),
                 slotFile("cmdline", 200, old: nil, slotB: true)]
    let room = UpdatePlan.slotRoom(files, free: 90 * MiB, cluster: 4096, margin: MiB)
    #expect(!room.fits)
    #expect(room.available == 90 * MiB)
  }

  @Test func theOldFilesOfTheSlotGiveTheirRoomBack() {
    // The slot already holds the last build: writing the next one over it needs no more room than it had.
    let files = [slotFile("kernel", 5 * MiB, old: 5 * MiB, slotB: true), slotFile("bootfs", 145 * MiB, old: 145 * MiB, slotB: true),
                 slotFile("cmdline", 200, old: 190, slotB: true)]
    #expect(UpdatePlan.slotRoom(files, free: 2 * MiB, cluster: 4096, margin: MiB).fits)
    #expect(!UpdatePlan.slotRoom(files, free: 0, cluster: 4096, margin: 2 * 150 * MiB).fits, "a margin of its own is kept")
  }

  @Test func theMarginIsKept() {
    let files = [slotFile("kernel", MiB, old: nil, slotB: true)]
    #expect(UpdatePlan.slotRoom(files, free: 2 * MiB, cluster: 4096, margin: MiB).fits)
    #expect(!UpdatePlan.slotRoom(files, free: 2 * MiB - 1, cluster: 4096, margin: MiB).fits)
  }
}
