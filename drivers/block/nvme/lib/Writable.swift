// SPDX-License-Identifier: BSD-3-Clause

// Which NVMe disks may be written. A machine's disks hold other systems, so
// every one is read-only but for two things: QEMU's scratch disk, wholly,
// in the build of the driver one test's image has (../Scratch.swift); and
// one partition of a disk, that the driver's record names by its unique
// GUID (`write-partition`, driver(6)), which only an image made for it says.

import Node
import Sd

public enum NvmeWritable {
  /// Whether the controller `id`, on the function of PCI vendor `vendor`, may
  /// be written by a build that writes the scratch disk (`scratch`): its
  /// vendor, on the function and in Identify, is QEMU's, and its serial
  /// number the scratch disk's.
  public static func allows(_ id: NvmeIdentity, function vendor: UInt16, scratch: Bool) -> Bool {
    scratch && vendor == 0x1B36 && id.vendor == 0x1B36 && NodeIPC.same(id.serial, "athanor-scratch")
  }

  public enum Choice: Equatable, Sendable {
    /// No partition of the disk is one of the named.
    case none
    /// One may be, and none is to be written: why.
    case refused(String)
    case partition(name: String, first: UInt64, last: UInt64)
  }

  /// The partition of a disk that may be written: the one whose unique GUID
  /// is in `named`, its type Taisce's. Its place is believed only from a
  /// table with nothing wrong: both copies good and the same, read twice
  /// with the same answer, every partition inside the usable blocks, no two
  /// sharing one, and no second partition with a named GUID.
  public static func choose(_ named: [[UInt8]], sectorSize: Int, sectors: UInt64,
                            _ read: (_ sector: UInt64, _ count: Int) -> [UInt8]?) -> Choice {
    guard !named.isEmpty else { return .none }
    guard let one = GPT.Table.copies(sectorSize: sectorSize, sectors: sectors, read) else { return .none }
    guard let table = one.primary, let backup = one.backup else {
      return .refused("a copy of its partition table is damaged")
    }
    guard table.holdsTheSame(as: backup) else { return .refused("the two copies of its partition table differ") }
    guard let again = GPT.Table.copies(sectorSize: sectorSize, sectors: sectors, read), again.primary == table,
      again.backup == backup
    else { return .refused("its partition table changed as it was read") }
    do throws(GPT.Failure) { try table.checkEditable() } catch { return .refused("its partition table's bounds are wrong") }
    let all = table.used
    for (i, e) in all.enumerated() {
      guard e.first <= e.last, e.first >= table.firstUsable, e.last <= table.lastUsable else {
        return .refused("a partition of its table lies outside the usable blocks")
      }
      for o in all[(i + 1)...] where e.first <= o.last && o.first <= e.last {
        return .refused("two partitions of its table overlap")
      }
    }
    var found: GPT.Entry?
    for e in all {
      var isNamed = false
      for g in named where g == e.unique { isNamed = true }
      guard isNamed else { continue }
      guard found == nil else { return .refused("two of its partitions have a GUID that may be written") }
      found = e
    }
    guard let e = found else { return .none }
    guard e.type == GPT.taisceType else { return .refused("the partition named is not Taisce's by its type") }
    return .partition(name: e.name, first: e.first, last: e.last)
  }

  /// The GUIDs `--write-partition=GUID` arguments give, or with `show` the
  /// `--show-partition=GUID` ones: found and said as they would be, and not
  /// written.
  public static func named(_ arguments: [String], show: Bool = false) -> [[UInt8]] {
    let prefix = Array((show ? "--show-partition=" : "--write-partition=").utf8)
    var out: [[UInt8]] = []
    for a in arguments {
      let b = Array(a.utf8)
      guard b.starts(with: prefix), let g = GPT.guid(String(decoding: b[prefix.count...], as: UTF8.self)) else { continue }
      out.append(g)
    }
    return out
  }
}
