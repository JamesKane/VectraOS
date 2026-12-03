// SPDX-License-Identifier: BSD-3-Clause

// The video engine's host-visible registers and the sequences that use only
// them (linlon-vpu 00 section 0.7, 01): the identification words, the usable
// core mask, the job queue's entries, the automatic power-off straps and the
// LSID control words. The register files are protocols so that a host test
// can answer them; bin/vpu gives them the two mapped windows.

/// A window of 32-bit registers, as bin/vpu maps them (the RCSU's and the engine's).
public protocol VPURegisterFile {
  func load32(_ offset: Int) -> UInt32
  func store32(_ offset: Int, _ value: UInt32)
  /// Makes every earlier store to memory the engine reads visible before the next register write.
  func barrier()
}

public protocol VPUClock {
  func now() -> Int64
  /// Waits about `nanoseconds` (a short wait may spin).
  func pause(nanoseconds: Int64)
}

/// The engine's global registers (01 section 1.1), from the start of its window.
public enum VPURegister {
  public static let hardwareID = 0x00
  public static let enable = 0x04
  public static let coreCount = 0x08
  public static let lsidCount = 0x0C
  public static let coreLSID = 0x10
  public static let jobQueue = 0x14
  public static let irqSummary = 0x18
  public static let clockForce = 0x24
  public static let svnRevision = 0x30
  public static let fuse = 0x34
  public static let busControl = 0x44
  public static let reset = 0x50
}

/// One session slot's registers (01 section 1.4): 64 bytes at 0x200 + 0x40 n.
public enum LSIDRegister {
  public static let first = 0x200
  public static let stride = 0x40
  public static let control = 0x00
  public static let mmuControl = 0x04
  public static let nonProtected = 0x08
  public static let allocation = 0x0C
  public static let flushAll = 0x10
  public static let schedule = 0x14
  public static let terminate = 0x18
  public static let engineInterrupt = 0x1C
  public static let hostDoorbell = 0x20
  public static let busAttribute = 0x30  // four words

  public static func base(_ lsid: Int) -> Int { first + stride * lsid }
}

/// The RCSU's registers that the engine's bring-up uses (sky1-soc 02 section 2.4.3), and the memory
/// repair block the board's own tables put at its start (the `DMRP` method of the DSDT).
public enum VPURCSU {
  public static let repairPass = 0x10
  public static let repairEnable = 0x14
  public static let repairBusy = 0x18
  public static let clockGating = 0x21C
  public static let strap0 = 0x300
  public static let strap2 = 0x308
  public static let qChannelClockGating: UInt32 = 1
}

/// `HARDWARE_ID` (00 section 0.1.1).
public struct VPUHardwareID: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }
  public var product: UInt32 { raw >> 16 }
  public var revision: UInt32 { raw >> 8 & 0xFF }
  public var patch: UInt32 { raw & 0xFF }

  /// The family the vendor's tables name, or nil for a product no driver of this family may touch.
  public var family: String? {
    switch product {
    case 0x5650: return "v500"
    case 0x5655: return "v550"
    case 0x5660, 0x5661: return "v61"
    case 0x5662, 0x5663, 0x5664: return "v52_v76"
    default: return nil
    }
  }
  public var isSupported: Bool { family != nil }
}

/// `SVNREV` (00 section 0.1.1).
public enum VPUVariant: Equatable, Sendable {
  /// Software-controlled per-core power-off and memory repair: the ENPWOFF step applies.
  case softPowerOff
  /// Limited to 4096 x 4096 for H.264, HEVC, VP9, AV1 and AVS2.
  case limited4K
  case other

  public init(svnRevision: UInt32) {
    switch svnRevision {
    case 0xE0C1_AFE1: self = .softPowerOff
    case 0x80E1_1117: self = .limited4K
    default: self = .other
    }
  }
}

/// `FUSE` (01 section 1.1): a set bit disables the formats.
public struct VPUFuses: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }
  public var afbcDisabled: Bool { raw & 1 != 0 }
  public var realVideoDisabled: Bool { raw & 2 != 0 }
  public var vpxDisabled: Bool { raw & 4 != 0 }
  public var hevcDisabled: Bool { raw & 8 != 0 }
}

public enum VPUCores {
  /// The usable cores (00 section 0.7.1): the cores `STRAP_PIN2[7:4]` doesn't fuse off, among the lowest
  /// `implemented`; then, if `cap` is under their number, the lowest `cap` of them. 0 is no usable core.
  public static func usableMask(strap2: UInt32, implemented: Int, cap: Int = 8) -> UInt8 {
    let present: UInt32 = implemented >= 4 ? 0xF : (UInt32(1) << UInt32(max(implemented, 0))) - 1
    let mask = (~strap2 >> 4) & 0xF & present
    var kept: UInt32 = 0
    var count = 0
    for core in 0..<4 where mask & (1 << UInt32(core)) != 0 {
      if count < cap {
        kept |= 1 << UInt32(core)
        count += 1
      }
    }
    return UInt8(truncatingIfNeeded: kept)
  }

  public static func count(_ mask: UInt8) -> Int { mask.nonzeroBitCount }

  /// The highest usable core, or nil.
  public static func highest(_ mask: UInt8) -> Int? { mask == 0 ? nil : 7 - mask.leadingZeroBitCount }

  /// The new `STRAP_PIN0` for the ENPWOFF step (00 section 0.7.3): bits [27:0] kept, [31:28] the cores that may
  /// power off by themselves: on power-up the absent ones, on power-down all of them.
  public static func powerOffStrap(current: UInt32, mask: UInt8, powerDown: Bool) -> UInt32 {
    let enable: UInt32 = powerDown ? 0xF : (~UInt32(mask) & 0xF)
    return (current & 0x0FFF_FFFF) | (enable << 28)
  }

  /// The memory repair group of core `n` in the board's `DMRP` block: the top's is 1, core n's is 2 << n.
  public static func repairGroup(core: Int) -> UInt32 { 2 << UInt32(core) }
}

/// `JOBQUEUE` (01 section 1.3): four 8-bit entries, `[3:0]` the LSID (0xF empty), `[7:4]` its cores minus one.
public enum VPUJobQueue {
  public static let empty: UInt32 = 0x0F0F_0F0F

  public static func entry(_ raw: UInt32, _ index: Int) -> UInt8 { UInt8(truncatingIfNeeded: raw >> UInt32(8 * index)) }

  static func live(_ raw: UInt32) -> [UInt8] {
    var out: [UInt8] = []
    for i in 0..<4 {
      let e = entry(raw, i)
      if e != 0xFF && e & 0xF != 0xF { out.append(e) }
    }
    return out
  }

  /// The LSIDs queued, head first (an obsoleted 0xFF entry skipped).
  public static func lsids(_ raw: UInt32) -> [Int] { live(raw).map { Int($0 & 0xF) } }

  /// The queue with `lsid` added for `cores`, or nil if it has no empty entry; unchanged if `lsid` is in it.
  public static func adding(_ raw: UInt32, lsid: Int, cores: Int) -> UInt32? {
    if lsids(raw).contains(lsid) { return raw }
    var entries = live(raw)
    if entries.count >= 4 { return nil }
    entries.append(UInt8(((cores - 1) & 0xF) << 4 | (lsid & 0xF)))
    return pack(entries)
  }

  /// The queue with every entry of `lsid` taken out and the rest packed toward the head.
  public static func removing(_ raw: UInt32, lsid: Int) -> UInt32 {
    var entries: [UInt8] = []
    for e in live(raw) where Int(e & 0xF) != lsid { entries.append(e) }
    return pack(entries)
  }

  static func pack(_ entries: [UInt8]) -> UInt32 {
    var out: UInt32 = 0
    for i in 0..<4 { out |= UInt32(i < entries.count ? entries[i] : 0x0F) << UInt32(8 * i) }
    return out
  }
}

/// What a LSID's `CTRL` word is for a session (01 section 1.4.1 step 4): the cores it may not use, and how many it may.
public func vpuLSIDControl(coreMask: UInt8, cores: Int) -> UInt32 {
  (UInt32(~coreMask) & 0xFF) | UInt32(cores & 0xF) << 8
}

/// A number in hexadecimal, `0x` first.
public func vpuHex(_ v: UInt64) -> String {
  let d = Array("0123456789abcdef".utf8)
  var out: [UInt8] = Array("0x".utf8)
  var started = false
  for i in stride(from: 15, through: 0, by: -1) {
    let nibble = Int(v >> UInt64(4 * i) & 0xF)
    if nibble != 0 { started = true }
    if started || i == 0 { out.append(d[nibble]) }
  }
  return String(decoding: out, as: UTF8.self)
}
