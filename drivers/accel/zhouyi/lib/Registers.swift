// SPDX-License-Identifier: BSD-3-Clause

// The Zhouyi v3 NPU's host-visible registers (zhouyi-npu 01): the task
// scheduling manager's identification and command words, a command pool's
// registers and a cluster's. The register file and the clock are protocols,
// so that a host test can answer them; bin/zhouyi gives them the mapped
// window and the monotonic clock.

/// The NPU's 64 KiB register window, as bin/zhouyi maps it.
public protocol ZhouyiRegisterFile {
  func load32(_ offset: Int) -> UInt32
  func store32(_ offset: Int, _ value: UInt32)
  /// Makes every earlier store to memory the NPU reads visible before the next register write.
  func barrier()
}

public protocol ZhouyiClock {
  func now() -> Int64
  /// Waits about `nanoseconds` (a short wait may spin).
  func pause(nanoseconds: Int64)
}

/// The TSM's global registers (01 sections 1.2 and 1.3).
public enum ZhouyiRegister {
  public static let commandHandle = 0x000
  public static let commandInfo = 0x004
  public static let commandAddressHigh = 0x008
  public static let commandAddressLow = 0x00C
  public static let config = 0x010
  public static let buildInfo = 0x014
  public static let status = 0x018
  public static let softReset = 0x020
  public static let revision = 0x050
  public static let tickLow = 0x060
  public static let tickHigh = 0x064
  public static let tickControl = 0x068
  public static let debugPage = 0x1F00
  public static let gmControl = 0x2070

  /// The most command pools a TSM has (01 section 1.1), and the most clusters.
  public static let maxPools = 8
  public static let maxClusters = 8

  /// The bit of `status` that says the last command failed.
  public static let statusFailed: UInt32 = 1 << 31
}

/// A command pool's registers (01 section 1.5): 64 bytes at 0x800 + 0x40 n.
public enum ZhouyiPoolRegister {
  public static let first = 0x800
  public static let stride = 0x40
  public static let config = 0x00
  public static let status = 0x04
  public static let interruptControl = 0x08
  public static let interruptStatus = 0x0C
  public static let signal = 0x10
  public static let firstBadCommand = 0x14
  public static let lastCommand = 0x18
  public static let secure = 0x1C
  public static let signalFlag = 0x20
  public static let interruptTCB = 0x24

  public static func base(_ pool: Int) -> Int { first + stride * pool }
}

/// A cluster's registers (01 section 1.4): 32 bytes at 0xC00 + 0x20 n.
public enum ZhouyiClusterRegister {
  public static let first = 0xC00
  public static let stride = 0x20
  public static let config = 0x00
  public static let control = 0x04

  public static func base(_ cluster: Int) -> Int { first + stride * cluster }
}

/// `TSM_REVISION` (01 section 1.2): which part this is.
public struct ZhouyiRevision: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }

  /// The v3 part's two values (02 section 2.2); every other value is another version or none this driver serves.
  public var isV3: Bool { raw == 0x0001_0000 || raw == 0x0001_0003 }

  /// The ISA version the vendor's enumeration gives it (03 section 3.3), 0 for an unknown value.
  public var isaVersion: Int {
    switch raw {
    case 0x0000_0000: return 1
    case 0x0000_0100: return 2
    case 0x0000_0200: return 3
    case 0x0000_0300: return 4
    case 0x0001_0000, 0x0001_0003: return 5
    case 0x0001_0100: return 6
    default: return 0
    }
  }

  public var implementation: UInt32 { raw >> 24 & 0xF }
  public var primaryPart: UInt32 { raw >> 16 & 0xFF }
  public var secondaryPart: UInt32 { raw >> 8 & 0xFF }
  public var major: UInt32 { raw >> 4 & 0xF }
  public var minor: UInt32 { raw & 0xF }
}

/// `TSM_BUILD_INFO` (01 section 1.2).
public struct ZhouyiBuildInfo: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }
  /// The most partitions: the field plus one.
  public var maxPartitions: Int { Int(raw >> 24 & 3) + 1 }
  public var commandPools: Int { Int(raw >> 16 & 0xF) }
}

/// `CLUSTER_CONFIG` (01 section 1.4).
public struct ZhouyiClusterConfig: Equatable, Sendable {
  public let raw: UInt32
  public init(_ raw: UInt32) { self.raw = raw }
  public var present: Bool { raw & (1 << 12) != 0 }
  public var cores: Int { Int(raw >> 8 & 0xF) }
  public var aiffsPerCore: Int { Int(raw >> 4 & 0xF) }
  public var tecsPerCore: Int { Int(raw & 0xF) }
  /// Bits `[11:0]`, which an enabling `CLUSTER_CONTROL` copies (02 section 2.3).
  public var enableField: UInt32 { raw & 0xFFF }
}

/// The global memory's size code (01 section 1.6) in bytes: 0 is 512 KiB, `n` of 1 to 7 is `1 MiB << (n - 1)`.
public func zhouyiGlobalMemoryBytes(code: UInt32) -> UInt64 {
  if code == 0 { return 512 << 10 }
  return (1 << 20) << UInt64(min(code, 7) - 1)
}

/// `CMD_POOL_STATUS` and `CMD_POOL_INTR_STATUS` bits (01 sections 1.5 and 1.5.2).
public enum ZhouyiEvent {
  public static let done: UInt32 = 1 << 0
  public static let exception: UInt32 = 1 << 2
  public static let fault: UInt32 = 1 << 3
  public static let error: UInt32 = 1 << 4
  public static let signal: UInt32 = 1 << 5
  public static let idle: UInt32 = 1 << 6
  public static let tecLevel: UInt32 = 1 << 8
  public static let poolLevel: UInt32 = 1 << 11
  /// Bits that say the interrupt is for this pool (01 section 1.5.2).
  public static let worthHandling: UInt32 = 0xF1F
  /// error, fault and exception: the job failed.
  public static let abnormal: UInt32 = 0x1C
  /// error and fault: the pool must be aborted.
  public static let serious: UInt32 = 0x18
}

/// The interrupt enables the driver writes (01 section 1.7).
public enum ZhouyiInterruptEnable {
  public static let normal: UInt32 = 0x63D
  public static let withTEC: UInt32 = 0x73D
  public static let off: UInt32 = 0
}

/// `0x...` for a register word or an address, in lowercase.
public func zhouyiHex(_ v: UInt64) -> String {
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
