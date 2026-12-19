// SPDX-License-Identifier: BSD-3-Clause

// The update's plan (update(8), D202): which of the ESP's files are
// replaced, where each new copy is written, and whether the room allows it
// beside the old. Pure: no volume, no files. bin/update reads the ESP's
// files and free space, asks this, and carries the steps out; the host
// tests (UpdatePlanTests) give it sizes.
//
// A new copy is written beside the old, as `NAME.new`, read back, and swapped
// in by renames; the old is let go last. That needs room for the new copy
// while the old is there. Where the ESP has no room for one, that file is
// written over the old, in place, and a cut in that write loses the old
// file: the plan says which, and the program says so.

/// What the update does to one ESP.
public enum UpdatePlan {
  /// A file of the system an update replaces: its label on the command line,
  /// where it is in the ESP, the new size, and the size of the one there (nil if none).
  public struct File: Equatable, Sendable {
    public var label: String
    public var path: [String]
    public var size: UInt64
    public var old: UInt64?
    public init(label: String, path: [String], size: UInt64, old: UInt64?) {
      self.label = label
      self.path = path
      self.size = size
      self.old = old
    }
    public var name: String { path.last ?? label }
  }

  /// How a file is written.
  public enum Way: Equatable, Sendable {
    /// As `NAME.new` beside the old one, then swapped in.
    case beside
    /// Over the old one.
    case inPlace
  }

  public struct Step: Equatable, Sendable {
    public var file: File
    public var way: Way
  }

  /// The labels, in the order the files are written, and where each is in
  /// the ESP (the installer's layout, D192). The loader's name is the one
  /// the ESP has in `EFI/vectra`, which the program looks up.
  public static let labels = ["kernel", "bootfs", "cmdline", "loader"]
  public static func place(_ label: String) -> [String]? {
    // By bytes: String's == needs Unicode tables, which tier 0 programs don't link.
    if same(label, "kernel") { return ["croi", "kernel.elf"] }
    if same(label, "bootfs") { return ["croi", "bootfs.img"] }
    if same(label, "cmdline") { return ["croi", "cmdline"] }
    if same(label, "loader") { return ["EFI", "vectra"] }
    return nil
  }

  /// Whether two strings are the same bytes.
  public static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  /// A file's name for the copy written beside it, and for the old one while the swap is made.
  public static func staged(_ name: String) -> String { name + ".new" }
  public static func replaced(_ name: String) -> String { name + ".old" }

  /// `size` in whole clusters.
  public static func clusters(_ size: UInt64, of cluster: UInt64) -> UInt64 {
    cluster == 0 ? size : (size + cluster - 1) / cluster * cluster
  }

  /// Whether `name` is a loader's: a file of `EFI/vectra` that firmware starts, ending `.EFI`.
  public static func isLoader(_ name: String) -> Bool {
    let n = Array(name.utf8)
    guard n.count > 4 else { return false }
    let tail = n[(n.count - 4)...].map { $0 | 0x20 }
    return tail.elementsEqual(".efi".utf8)
  }

  /// How each file is written, given the ESP's `free` bytes, its `cluster` size and a
  /// `margin` to keep (the directories and the FAT grow too). The new copies that are
  /// written beside the old need their room at the same time, since the old ones are let go
  /// only when every file is in: a file is written beside while all those before it, and it,
  /// fit; the others are written in place. A file whose old copy isn't there can't be written
  /// in place: nil says the room is short for it.
  public static func plan(_ files: [File], free: UInt64, cluster: UInt64, margin: UInt64, inPlaceOnly: Bool = false) -> [Step]? {
    var room = free > margin ? free - margin : 0
    var steps: [Step] = []
    for f in files {
      let need = clusters(f.size, of: cluster)
      if !inPlaceOnly, need <= room {
        room -= need
        steps.append(Step(file: f, way: .beside))
      } else if f.old != nil {
        steps.append(Step(file: f, way: .inPlace))
      } else {
        return nil
      }
    }
    return steps
  }

  // MARK: Slots (D204)

  /// The labels a slot holds: a slot is a whole system, the loader being the one file both share.
  public static let slotLabels = ["kernel", "bootfs", "cmdline"]

  /// Where a label's file is in slot B (`croi/b/NAME`), or in slot A, the installer's layout (`place`).
  public static func place(_ label: String, slotB: Bool) -> [String]? {
    guard var p = place(label) else { return nil }
    if slotB, !same(label, "loader") { p.insert("b", at: p.count - 1) }
    return p
  }

  /// Whether a second slot fits: the new files in the inactive slot, each over the old one there
  /// (`File.old`) where there is one, given the ESP's `free` bytes, its `cluster` size and a `margin` to keep.
  public struct SlotRoom: Equatable, Sendable {
    /// Bytes the new files take, in whole clusters.
    public var need: UInt64
    /// Bytes there are to write them in: the free space, and what the old files there give back.
    public var available: UInt64
    public var fits: Bool
  }

  public static func slotRoom(_ files: [File], free: UInt64, cluster: UInt64, margin: UInt64) -> SlotRoom {
    var need: UInt64 = 0, back: UInt64 = 0
    for f in files {
      need += clusters(f.size, of: cluster)
      back += clusters(f.old ?? 0, of: cluster)
    }
    let available = free + back
    return SlotRoom(need: need, available: available, fits: need + margin <= available)
  }

  /// The FNV-1a hash over bytes, taken a piece at a time: the sum the program reads the source
  /// with and the file back with, so the source isn't read twice across a link.
  public struct Sum: Equatable, Sendable {
    public private(set) var value: UInt64 = 0xCBF2_9CE4_8422_2325
    public private(set) var count: UInt64 = 0
    public init() {}
    public mutating func add(_ bytes: [UInt8]) {
      var h = value
      for b in bytes {
        h ^= UInt64(b)
        h = h &* 0x0000_0100_0000_01B3
      }
      value = h
      count += UInt64(bytes.count)
    }
  }
}
