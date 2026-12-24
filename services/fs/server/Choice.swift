// SPDX-License-Identifier: BSD-3-Clause

// Which of the partitions fs is given holds its volume, or is where one is
// to be made (fs(4)). A disk that may not be written is passed over before
// anything on it is looked at, since mounting a volume writes to it. One is
// made only where there is nothing: a partition that holds something fs
// doesn't know is left as it is.

import Sd
import Sys
import Taisce

public enum VolumeChoice {
  /// What a partition's bytes are: a volume (one that can't be mounted
  /// too), nothing, or something else.
  public enum Contents: Equatable, Sendable { case volume, blank, other }

  /// A partition named, and what its disk's `ctl` says: nil if it can't be read.
  public struct Place: Sendable {
    public var path: String
    public var control: SdControl?
    public init(path: String, control: SdControl?) {
      self.path = path
      self.control = control
    }

    /// Why nothing on it may be looked at, or nil.
    public var refusal: String? {
      guard let control else { return "its ctl can't be read" }
      var name = path.utf8[...]
      if let slash = name.lastIndex(of: 0x2F) { name = name[name.index(after: slash)...] }
      if control.isReadOnly(String(decoding: name, as: UTF8.self)) { return "read-only" }
      // The whole of a disk that has partitions: they are what is on it.
      if path.utf8.reversed().starts(with: "/data".utf8.reversed()), control.partitions.count > 1 { return "it has partitions" }
      return nil
    }
  }

  /// The first of `places` that holds a volume, or, `formatting`, if none
  /// does the first with nothing on it; `passed` hears why each other was not
  /// taken.
  public static func choose(_ places: [Place], formatting: Bool, contents: (String) -> Contents,
                            passed: (String, String) -> Void) -> (path: String, format: Bool)?
  {
    var blank: String?
    for p in places {
      if let why = p.refusal {
        passed(p.path, why)
        continue
      }
      switch contents(p.path) {
      case .volume: return (p.path, false)
      case .other: passed(p.path, "it holds something else")
      case .blank:
        if !formatting { passed(p.path, "it is blank") } else if blank == nil { blank = p.path }
      }
    }
    return blank.map { ($0, true) }
  }

  /// How much at each end of a partition with nothing on it is zeros.
  static let ends: UInt64 = 1 << 20

  /// What `file` holds: it is only read.
  public static func contents(of file: SdFile) -> Contents {
    var device = VolumeDevice(NodeDevice(file))
    do throws(TaisceError) {
      _ = try Volume.newestSuperblock(&device)
      return .volume
    } catch .notAVolume {
    } catch {
      // One that can't be read, or is damaged, is never made anew.
      return .volume
    }
    let n = Swift.min(ends, file.size)
    for at in [0, file.size - n] {
      guard let bytes = try? file.read(at: at, count: Int(n)) else { return .other }
      for b in bytes where b != 0 { return .other }
    }
    return .blank
  }
}
