// SPDX-License-Identifier: BSD-3-Clause

// What the driver does once devmgr has powered the engine's top, enabled its
// clock and pulsed its reset (linlon-vpu 00 section 0.7.2 steps 4 to 8): the
// RCSU's Q-channel clock gating, the identification and the core mask, each
// usable core's memory repair, the automatic power-off straps and the bus
// control word. A step that can't be taken stops the sequence; the lines it
// leaves are the driver's status.

/// A step that stopped the bring-up.
public enum VPUPowerError: Error, Equatable, Sendable, CustomStringConvertible {
  case unsupportedProduct(UInt32)
  case noUsableCore(strap2: UInt32, implemented: Int)

  public var description: String {
    switch self {
    case .unsupportedProduct(let id): return "HARDWARE_ID \(vpuHex(UInt64(id))) is no product of the Mali-V family"
    case .noUsableCore(let strap, let n):
      return "no usable core: STRAP_PIN2 \(vpuHex(UInt64(strap))), \(n) implemented"
    }
  }
}

/// What the engine said it is.
public struct VPUProbe: Equatable, Sendable {
  public var id: VPUHardwareID
  public var svnRevision: UInt32
  public var fuses: VPUFuses
  public var coreCount: Int
  public var lsidCount: Int
  public var strap2: UInt32
  public var coreMask: UInt8

  public var variant: VPUVariant { VPUVariant(svnRevision: svnRevision) }
  public var usableCores: Int { VPUCores.count(coreMask) }
}

public enum VPUPowerUp {
  /// The bus control word every power-up writes (01 section 1.2): AXI burst split 512, default reference mode.
  public static let busControl: UInt32 = 0x2
  /// The memory repair's wait, and a register's.
  public static let repairTimeout: Int64 = 20_000_000

  /// The bring-up. `rcsu` and `engine` are the two windows; `lines` gets what each step did. `coreCap` limits the
  /// cores used (00 section 0.7.1).
  public static func run<R: VPURegisterFile, E: VPURegisterFile, C: VPUClock>(
    rcsu: R, engine: E, clock: C, coreCap: Int = 4, lines: inout [String]
  ) throws(VPUPowerError) -> VPUProbe {
    // Q-channel clock gating on (after the reset, which devmgr has pulsed).
    rcsu.store32(VPURCSU.clockGating, rcsu.load32(VPURCSU.clockGating) | VPURCSU.qChannelClockGating)
    lines.append("Q-channel clock gating on, RCSU PGCTRL \(vpuHex(UInt64(rcsu.load32(VPURCSU.clockGating))))")

    let id = VPUHardwareID(engine.load32(VPURegister.hardwareID))
    guard id.isSupported else { throw .unsupportedProduct(id.raw) }
    var probe = VPUProbe(
      id: id, svnRevision: engine.load32(VPURegister.svnRevision), fuses: VPUFuses(engine.load32(VPURegister.fuse)),
      coreCount: Int(engine.load32(VPURegister.coreCount)), lsidCount: Int(engine.load32(VPURegister.lsidCount)),
      strap2: rcsu.load32(VPURCSU.strap2), coreMask: 0)
    probe.coreMask = VPUCores.usableMask(strap2: probe.strap2, implemented: probe.coreCount, cap: coreCap)
    lines.append(
      "HARDWARE_ID \(vpuHex(UInt64(id.raw))): \(id.family ?? "?") r\(id.revision)p\(id.patch), SVNREV "
        + "\(vpuHex(UInt64(probe.svnRevision))), FUSE \(vpuHex(UInt64(probe.fuses.raw)))")
    lines.append(
      "\(probe.coreCount) cores, \(probe.lsidCount) LSIDs, STRAP_PIN2 \(vpuHex(UInt64(probe.strap2))): "
        + "usable core mask \(vpuHex(UInt64(probe.coreMask))) (\(probe.usableCores))")
    guard probe.coreMask != 0 else { throw .noUsableCore(strap2: probe.strap2, implemented: probe.coreCount) }

    // Each usable core's memory repair, after the reset (it powered the cores off).
    for core in 0..<4 where probe.coreMask & (1 << UInt8(core)) != 0 {
      let done = repair(rcsu, group: VPUCores.repairGroup(core: core), clock: clock)
      lines.append(
        "core \(core) memory repair " + (done ? "passed" : "did not complete") + ", PASS \(vpuHex(UInt64(rcsu.load32(VPURCSU.repairPass)))), BUSY "
          + vpuHex(UInt64(rcsu.load32(VPURCSU.repairBusy))))
    }

    if probe.variant == .softPowerOff {
      let strap = VPUCores.powerOffStrap(current: rcsu.load32(VPURCSU.strap0), mask: probe.coreMask, powerDown: false)
      rcsu.store32(VPURCSU.strap0, strap)
      engine.store32(VPURegister.reset, 1)
      engine.store32(VPURegister.clockForce, 0)
      lines.append("ENPWOFF: STRAP_PIN0 \(vpuHex(UInt64(strap))), engine soft reset, CLKFORCE 0")
    } else {
      lines.append("no ENPWOFF step: SVNREV is not the soft power-off variant")
    }
    engine.store32(VPURegister.busControl, busControl)
    return probe
  }

  /// The repair block's handshake (the DSDT's `DMRP`): wait until it isn't busy, enable the group, wait until its
  /// pass field reads 3, disable it. False if either wait ran out.
  public static func repair<R: VPURegisterFile, C: VPUClock>(_ rcsu: R, group: UInt32, clock: C) -> Bool {
    let deadline = clock.now() + repairTimeout
    while (rcsu.load32(VPURCSU.repairBusy) >> 16) & 0xFFFF != 0 {
      if clock.now() > deadline { return false }
      clock.pause(nanoseconds: 1_000)
    }
    rcsu.store32(VPURCSU.repairEnable, group)
    var passed = true
    while (rcsu.load32(VPURCSU.repairPass) >> 1) & 3 != 3 {
      if clock.now() > deadline {
        passed = false
        break
      }
      clock.pause(nanoseconds: 1_000)
    }
    rcsu.store32(VPURCSU.repairEnable, 0)
    return passed
  }
}
