// SPDX-License-Identifier: BSD-3-Clause

// What the driver does with registers alone, once devmgr has powered the NPU
// and its cores (zhouyi-npu 02 sections 2.1 to 2.3): the identification, the
// global soft reset and each partition's initialisation. Each step reads
// before it writes, and each wait is bounded.

/// A step that stopped the bring-up.
public enum ZhouyiError: Error, Equatable, Sendable, CustomStringConvertible {
  case unsupportedRevision(UInt32)
  case noCluster
  case resetFailed(UInt32)
  case clusterAbsent(Int)

  public var description: String {
    switch self {
    case .unsupportedRevision(let r): return "TSM_REVISION \(zhouyiHex(UInt64(r))) is not a Zhouyi v3 part"
    case .noCluster: return "no cluster reports itself present"
    case .resetFailed(let v): return "the soft reset read back \(zhouyiHex(UInt64(v))), not 0x2"
    case .clusterAbsent(let c): return "cluster \(c) of the partition's table is not present"
    }
  }
}

/// What the identification read.
public struct ZhouyiProbe: Equatable, Sendable {
  public var revision: ZhouyiRevision
  public var buildInfo: ZhouyiBuildInfo
  public var status: UInt32
  /// The configuration word of each of the eight clusters.
  public var clusters: [ZhouyiClusterConfig]

  public var presentClusters: [Int] {
    var out: [Int] = []
    for i in 0..<clusters.count where clusters[i].present { out.append(i) }
    return out
  }
  public var totalCores: Int {
    var n = 0
    for c in clusters where c.present { n += c.cores }
    return n
  }
}

public enum ZhouyiBringUp {
  /// How long the soft reset has to finish; the spec's own wait is 50 microseconds.
  public static let resetTimeout: Int64 = 1_000_000
  public static let resetWait: Int64 = 50_000

  /// The identification (02 section 2.2): reads only. Stops at a part that isn't v3.
  public static func identify<R: ZhouyiRegisterFile>(_ regs: R) throws(ZhouyiError) -> ZhouyiProbe {
    let revision = ZhouyiRevision(regs.load32(ZhouyiRegister.revision))
    guard revision.isV3 else { throw .unsupportedRevision(revision.raw) }
    var probe = ZhouyiProbe(
      revision: revision, buildInfo: ZhouyiBuildInfo(regs.load32(ZhouyiRegister.buildInfo)),
      status: regs.load32(ZhouyiRegister.status), clusters: [])
    for c in 0..<ZhouyiRegister.maxClusters {
      probe.clusters.append(ZhouyiClusterConfig(regs.load32(ZhouyiClusterRegister.base(c) + ZhouyiClusterRegister.config)))
    }
    guard !probe.presentClusters.isEmpty else { throw .noCluster }
    return probe
  }

  /// The global memory's size through the debug window (01 section 1.6): enable it on cluster 0, read, disable.
  public static func globalMemoryBytes<R: ZhouyiRegisterFile>(_ regs: R) -> UInt64 {
    regs.store32(ZhouyiRegister.debugPage, 0x1000)
    let word = regs.load32(ZhouyiRegister.gmControl)
    regs.store32(ZhouyiRegister.debugPage, 0)
    return zhouyiGlobalMemoryBytes(code: word >> 16 & 0xF)
  }

  /// The global soft reset (02 section 2.1 step 4): write 1, wait 50 microseconds, and the word must read exactly 2.
  /// A word that isn't 2 yet is read again until `resetTimeout`.
  public static func softReset<R: ZhouyiRegisterFile, C: ZhouyiClock>(_ regs: R, clock: C) throws(ZhouyiError) {
    regs.store32(ZhouyiRegister.softReset, 1)
    clock.pause(nanoseconds: resetWait)
    let deadline = clock.now() + resetTimeout
    var value = regs.load32(ZhouyiRegister.softReset)
    while value != 2 && clock.now() < deadline {
      clock.pause(nanoseconds: 10_000)
      value = regs.load32(ZhouyiRegister.softReset)
    }
    guard value == 2 else { throw .resetFailed(value) }
  }

  /// A partition's initialisation (02 section 2.3), command pool `partition` serving it, over `clusters` (the
  /// partition's table: on the Sky1, cluster 0). Every cluster listed must be present (step 6 of section 2.1).
  public static func initializePartition<R: ZhouyiRegisterFile>(
    _ regs: R, partition: Int, clusters: [Int]
  ) throws(ZhouyiError) {
    for c in clusters {
      let config = ZhouyiClusterConfig(regs.load32(ZhouyiClusterRegister.base(c) + ZhouyiClusterRegister.config))
      guard config.present else { throw .clusterAbsent(c) }
      regs.store32(
        ZhouyiClusterRegister.base(c) + ZhouyiClusterRegister.control,
        UInt32(partition) << 16 | 0x1000 | config.enableField)
    }
    let pool = ZhouyiPoolRegister.base(partition)
    regs.store32(pool + ZhouyiPoolRegister.config, UInt32(partition))
    regs.store32(pool + ZhouyiPoolRegister.secure, 1)
    regs.store32(pool + ZhouyiPoolRegister.interruptControl, ZhouyiInterruptEnable.normal)
    regs.store32(ZhouyiRegister.tickControl, 0x3)
  }

  /// The TSM's failure flag after a command (01 section 1.2.1): true if it was set, which it clears.
  public static func commandFailed<R: ZhouyiRegisterFile>(_ regs: R) -> Bool {
    let status = regs.load32(ZhouyiRegister.status)
    guard status & ZhouyiRegister.statusFailed != 0 else { return false }
    regs.store32(ZhouyiRegister.status, status & ~ZhouyiRegister.statusFailed)
    return true
  }
}
