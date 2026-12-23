// SPDX-License-Identifier: BSD-3-Clause

// What a controller may be sent. Every command is judged by one of these at
// the one place that puts it in a queue (`Nvme.Queues.submit`), from the
// words the controller will read, so that nothing before it, a request's
// checks or the partitions sd(3) serves, has to be right for the blocks
// that may not be written to stay as they are.

/// The blocks of a disk that may be changed.
public enum NvmeWindow: Equatable, Sendable {
  case none
  /// Every one: a test's scratch disk (Writable.swift).
  case whole
  /// One partition's, `last` included.
  case blocks(first: UInt64, last: UInt64)

  /// Whether `count` blocks from `first` all lie in it.
  public func covers(_ sector: UInt64, _ count: UInt64) -> Bool {
    guard count > 0 else { return false }
    switch self {
    case .none: return false
    case .whole: return true
    case .blocks(let first, let last):
      // Never the sum of the two, which can overflow.
      return sector >= first && sector <= last && count - 1 <= last - sector
    }
  }
}

public struct NvmeGate: Equatable, Sendable {
  public var window = NvmeWindow.none
  /// The namespace the window is of.
  public var namespace: UInt32 = 0

  public init(window: NvmeWindow = .none, namespace: UInt32 = 0) {
    self.window = window
    self.namespace = namespace
  }

  /// An admin command. Those that read, and those that make the queues,
  /// always; a feature is set only on a disk that is wholly ours. No other:
  /// a Format NVM or a Sanitize is of a whole namespace or more, so no
  /// partition can hold one, and firmware's commands change the controller.
  public func permits(admin opcode: UInt8) -> Bool {
    switch opcode {
    case Nvme.Opcode.identify, Nvme.Opcode.createCQ, Nvme.Opcode.createSQ: return true
    case Nvme.Opcode.setFeatures: return window == .whole
    default: return false
    }
  }

  /// An I/O command: `count` blocks from `sector`, or for Dataset
  /// Management (a trim) `ranges`, each a first block and a count.
  public func permits(io opcode: UInt8, namespace n: UInt32, sector: UInt64, count: UInt64,
                      ranges: [(sector: UInt64, count: UInt64)] = []) -> Bool {
    switch opcode {
    case Nvme.Opcode.read: return true
    case Nvme.Opcode.flush: return window != .none && n == namespace
    case Nvme.Opcode.write, Nvme.Opcode.writeUncorrectable, Nvme.Opcode.writeZeroes:
      return n == namespace && window.covers(sector, count)
    case Nvme.Opcode.datasetManagement:
      guard n == namespace, !ranges.isEmpty else { return false }
      for r in ranges where !window.covers(r.sector, r.count) { return false }
      return true
    default: return false
    }
  }
}
