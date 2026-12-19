// SPDX-License-Identifier: BSD-3-Clause

// The installer's plan (install(8), D192): what it asks, and what it will
// do to a disk's table, decided from the table alone. Pure: no device, no
// files. The program (system/install) reads the table, asks this for the
// plan, shows it, and carries it out; the host tests (InstallPlanTests)
// give it tables.
//
// The installer works in free space and never moves or resizes a partition
// (disk(1)): it makes a `taisce` partition there, and an EFI system
// partition too if it isn't to use one that is there.

import Node
import GPT

/// Why the installer won't (or can't) go on: the text it says, after `install:`.
public struct InstallFailure: Error, Equatable {
  public let text: String
  public init(_ text: String) { self.text = text }
}

/// The installer's answers, from its command line.
public struct Options: Equatable {
  /// Which ESP the system goes in.
  public enum Esp: Equatable {
    /// One of the disk's: a partition's name or `#N`, or nil for the only one.
    case existing(String?)
    /// A new partition, formatted.
    case made
  }

  /// The disk's sd(3) directory, `/dev/sdN0`.
  public var disk: String?
  public var esp: Esp?
  /// The new ESP's size in bytes; nil for the installer's choice.
  public var espSize: UInt64?
  /// The `taisce` partition's size in bytes; nil for the rest of the disk's free space.
  public var taisce: UInt64?
  /// Use the `taisce` partition that is there, and make none.
  public var keepTaisce = false
  /// Where the boot entry goes: `first` or `last` (D187).
  public var place: String?
  /// The stick's sd(3) directory, where the request goes; nil to find it.
  public var stick: String?
  /// No questions: what isn't answered is an error.
  public var yes = false

  public init() {}

  /// These answers, and where one is missing, `other`'s: the command line's
  /// over the stick's `\croi\install`.
  public func filling(from other: Options) -> Options {
    var o = self
    if o.disk == nil { o.disk = other.disk }
    if o.esp == nil { o.esp = other.esp }
    if o.espSize == nil { o.espSize = other.espSize }
    if o.taisce == nil, !o.keepTaisce {
      o.taisce = other.taisce
      o.keepTaisce = other.keepTaisce
    }
    if o.place == nil { o.place = other.place }
    if o.stick == nil { o.stick = other.stick }
    o.yes = yes || other.yes
    return o
  }

  /// The words of a file of answers: separated by spaces, tabs and newlines.
  public static func words(_ text: [UInt8]) -> [String] {
    text.split(whereSeparator: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }).map { String(decoding: $0, as: UTF8.self) }
  }

  public static let usage = """
    usage: install [--disk SD] [--esp new|NAME|#N] [--esp-size SIZE] [--taisce SIZE|rest|keep]
                   [--place first|last] [--stick SD] [--yes]
    """

  /// The options `args` (everything after the program's name) give.
  public static func parse(_ args: [String]) throws(InstallFailure) -> Options {
    var o = Options()
    var i = 0
    func value(_ flag: String) throws(InstallFailure) -> String {
      i += 1
      guard i < args.count else { throw InstallFailure("\(flag) needs a value\n" + usage) }
      return args[i]
    }
    while i < args.count {
      let a = args[i]
      if NodeIPC.same(a, "--yes") {
        o.yes = true
      } else if NodeIPC.same(a, "--disk") {
        o.disk = try value(a)
      } else if NodeIPC.same(a, "--stick") {
        o.stick = try value(a)
      } else if NodeIPC.same(a, "--esp") {
        let v = try value(a)
        o.esp = NodeIPC.same(v, "new") ? .made : .existing(v)
      } else if NodeIPC.same(a, "--esp-size") {
        let v = try value(a)
        guard let n = GPT.bytes(v), n > 0 else { throw InstallFailure("'\(v)' is not a size") }
        o.espSize = n
      } else if NodeIPC.same(a, "--taisce") {
        let v = try value(a)
        o.taisce = nil
        o.keepTaisce = false
        if NodeIPC.same(v, "keep") {
          o.keepTaisce = true
        } else if !NodeIPC.same(v, "rest"), !NodeIPC.same(v, "*") {
          guard let n = GPT.bytes(v), n > 0 else { throw InstallFailure("'\(v)' is not a size, `rest` or `keep`") }
          o.taisce = n
        }
      } else if NodeIPC.same(a, "--place") {
        let v = try value(a)
        guard NodeIPC.same(v, "first") || NodeIPC.same(v, "last") else {
          throw InstallFailure("--place is `first` or `last`, not '\(v)'")
        }
        o.place = v
      } else {
        throw InstallFailure("unknown argument '\(a)'\n" + usage)
      }
      i += 1
    }
    return o
  }
}

/// What the installer does to one disk.
public struct Plan: Equatable {
  /// The ESP the system goes in.
  public enum Esp: Equatable {
    case existing(GPT.Entry)
    /// Made: its name and its sectors.
    case made(name: String, sectors: UInt64)
  }

  public var esp: Esp
  /// The `taisce` partition's sectors, or nil for the largest free run left.
  public var taisceSectors: UInt64?
  /// The `taisce` partition that is there, kept: none is made.
  public var keepTaisce: GPT.Entry?

  /// Whether the plan changes the disk's table at all.
  public var changesTable: Bool {
    if case .made = esp { return true }
    return keepTaisce == nil
  }

  public static let taisceName = "taisce"
  /// The least a Taisce volume gets: below it fs's own structures don't fit usefully.
  public static let minTaisce: UInt64 = 64 << 20
  /// A new ESP's least size, and what it keeps beside the files.
  public static let minEsp: UInt64 = 128 << 20
  /// What an existing ESP must hold for the files: the bytes plus this.
  public static let espSlack: UInt64 = 4 << 20

  /// What a new ESP keeps beyond two copies of the files: an update writes
  /// the new files beside the old, and an A/B update may keep both.
  public static let espMargin: UInt64 = 64 << 20

  /// A new ESP's size for `payload` bytes of files: two copies of them and
  /// `espMargin`, at least `minEsp`, in whole MiB.
  public static func espSize(payload: UInt64) -> UInt64 {
    let want = 2 * payload + espMargin
    return max(minEsp, (want + GPT.alignment - 1) / GPT.alignment * GPT.alignment)
  }

  /// The plan for `table`, a disk named `disk`, to hold `payload` bytes of
  /// files; throws why not.
  public static func make(table: GPT.Table, disk: String, options: Options, payload: UInt64) throws(InstallFailure) -> Plan {
    do throws(GPT.Failure) { try table.checkEditable() } catch { throw InstallFailure("\(disk): \(error.description)") }
    let size = UInt64(table.sectorSize)
    // A `taisce` partition that is there is kept (`--taisce keep`), or is in the way: fs would find
    // one of the two.
    var keep: GPT.Entry? = nil
    let there = table.used.first { NodeIPC.same($0.name, taisceName) }
    if options.keepTaisce {
      guard let there, there.type == GPT.taisceType else {
        throw InstallFailure("\(disk) has no '\(taisceName)' partition of Taisce's type to keep")
      }
      keep = there
    } else if let there {
      throw InstallFailure("\(disk) has a partition named '\(taisceName)' already (part \(there.index + 1)): "
        + "--taisce keep uses it; or delete it with disk(1), or install on another disk")
    }
    // Without an answer: the disk's ESP if it has one, else a new one.
    let choice = options.esp ?? (table.used.contains { $0.type == GPT.efiType } ? .existing(nil) : .made)
    var makesEsp = true
    if case .existing = choice { makesEsp = false }
    if makesEsp || keep == nil, table.free().isEmpty {
      throw InstallFailure("\(disk) has no free space: the installer works in free space, and never moves or resizes a partition")
    }
    let esp: Esp
    switch choice {
    case .existing(let spec):
      esp = .existing(try existing(table, disk, spec, payload: payload))
    case .made:
      let bytes = options.espSize ?? espSize(payload: payload)
      guard bytes % size == 0 else { throw InstallFailure("an ESP's size is a whole number of \(size)-byte sectors") }
      guard bytes >= payload + espSlack else {
        throw InstallFailure("an ESP of \(GPT.sizeText(bytes)) can't hold \(GPT.sizeText(payload)) of files")
      }
      var name = "vectraos-esp"
      var n = 2
      while table.used.contains(where: { NodeIPC.same($0.name, name) }), n < 100 {
        name = "vectraos-esp\(n)"
        n += 1
      }
      esp = .made(name: name, sectors: bytes / size)
    }
    var sectors: UInt64? = nil
    if keep == nil, let want = options.taisce {
      guard want % size == 0 else { throw InstallFailure("a size is a whole number of \(size)-byte sectors") }
      guard want >= minTaisce else {
        throw InstallFailure("a Taisce volume of \(GPT.sizeText(want)) is under the \(GPT.sizeText(minTaisce)) it needs")
      }
      sectors = want / size
    }
    let plan = Plan(esp: esp, taisceSectors: sectors, keepTaisce: keep)
    // Try it on a copy: the space is there, in runs that hold both.
    var trial = table
    do throws(InstallFailure) {
      _ = try plan.apply(&trial, guid: { [UInt8](repeating: 0x5A, count: 16) })
    } catch {
      throw InstallFailure("\(disk): \(error.text)")
    }
    return plan
  }

  /// The existing ESP `spec` names (or the only one), big enough.
  static func existing(_ table: GPT.Table, _ disk: String, _ spec: String?, payload: UInt64) throws(InstallFailure) -> GPT.Entry {
    let esps = table.used.filter { $0.type == GPT.efiType }
    let pick: GPT.Entry
    if let spec {
      do throws(GPT.Failure) { pick = try table.find(spec) } catch { throw InstallFailure("\(disk): \(error.description)") }
      guard pick.type == GPT.efiType else {
        throw InstallFailure("\(disk): '\(spec)' (part \(pick.index + 1)) is not an EFI system partition")
      }
    } else {
      guard esps.count == 1 else {
        throw InstallFailure(esps.isEmpty
          ? "\(disk) has no EFI system partition: --esp new makes one"
          : "\(disk) has \(esps.count) EFI system partitions: --esp NAME (or #N) says which")
      }
      pick = esps[0]
    }
    let bytes = GPT.byteCount(pick.sectors, UInt64(table.sectorSize))
    guard bytes >= payload + espSlack else {
      throw InstallFailure("the ESP '\(pick.name)' is \(GPT.sizeText(bytes)), too small for \(GPT.sizeText(payload)) of files")
    }
    return pick
  }

  /// Makes the partitions in `table`, which then holds them: the ESP if it
  /// is new, then `taisce`. `guid` gives each new partition's unique GUID.
  /// Returns the ESP and the `taisce` partition's entries.
  public func apply(_ table: inout GPT.Table, guid: () -> [UInt8]) throws(InstallFailure) -> (esp: GPT.Entry, taisce: GPT.Entry) {
    let espEntry: GPT.Entry
    do throws(GPT.Failure) {
      switch esp {
      case .existing(let e):
        espEntry = e
      case .made(let name, let sectors):
        espEntry = try table.create(name: name, type: GPT.efiType, sectors: sectors, guid: guid())
      }
    } catch {
      throw InstallFailure(error.description)
    }
    if let keepTaisce { return (espEntry, keepTaisce) }
    // The room that is left for Taisce.
    let size = UInt64(table.sectorSize)
    let largest = table.free().map { $0.sectors }.max() ?? 0
    guard GPT.byteCount(largest, size) >= Plan.minTaisce else {
      throw InstallFailure(
        "\(largest == 0 ? "no free space is left" : "the largest free run left is \(GPT.sizeText(GPT.byteCount(largest, size)))") "
          + "for a Taisce volume, which needs \(GPT.sizeText(Plan.minTaisce)) at least")
    }
    let taisce: GPT.Entry
    do throws(GPT.Failure) {
      taisce = try table.create(name: Plan.taisceName, type: GPT.taisceType, sectors: taisceSectors, guid: guid())
    } catch {
      throw InstallFailure(error.description)
    }
    return (espEntry, taisce)
  }

  /// The plan in words, a line each.
  public func lines(sectorSize: Int) -> [String] {
    let size = UInt64(sectorSize)
    var out: [String] = []
    switch esp {
    case .existing(let e):
      out.append("use the ESP '\(e.name)' (part \(e.index + 1), \(GPT.sizeText(GPT.byteCount(e.sectors, size)))): add \\EFI\\vectra and \\croi, keep its other files")
    case .made(let name, let sectors):
      out.append("make an ESP '\(name)' of \(GPT.sizeText(GPT.byteCount(sectors, size))) in free space and format it FAT32")
    }
    if let keepTaisce {
      out.append("keep the partition 'taisce' (part \(keepTaisce.index + 1), \(GPT.sizeText(GPT.byteCount(keepTaisce.sectors, size)))): fs mounts its volume as it is")
      return out
    }
    out.append(taisceSectors.map { "make a partition 'taisce' of \(GPT.sizeText(GPT.byteCount($0, size))) in free space" }
      ?? "make a partition 'taisce' of the largest free space left")
    return out
  }
}

/// The name sd(3) serves the partition starting at sector `first` under,
/// as its unit's `ctl` lists it (`part NAME START END`); nil if it lists
/// none there. The table's own name isn't it: sd(3) changes spaces and
/// numbers a second of one name.
public func servedPartitionName(ctl: String, first: UInt64) -> String? {
  for line in ctl.utf8.split(separator: 0x0A) {
    let w = line.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    guard w.count == 4, NodeIPC.same(w[0], "part"), !NodeIPC.same(w[1], "data") else { continue }
    var start: UInt64 = 0, digits = !w[2].utf8.isEmpty
    for d in w[2].utf8 {
      guard d >= 0x30, d <= 0x39, start < UInt64.max / 10 - 1 else {
        digits = false
        break
      }
      start = start * 10 + UInt64(d - 0x30)
    }
    if digits, start == first { return w[1] }
  }
  return nil
}
