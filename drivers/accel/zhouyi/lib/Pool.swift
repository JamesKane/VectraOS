// SPDX-License-Identifier: BSD-3-Clause

// A command pool's lifecycle and its interrupt (zhouyi-npu 02 sections 2.5.1,
// 2.6 and 2.7): the TSM's commands, the interrupt's record and its
// acknowledgement, and the match of an interrupt to a job.

public enum ZhouyiCommand {
  public static let create: UInt32 = 1
  public static let destroy: UInt32 = 2
  public static let abort: UInt32 = 3
  public static let dispatch: UInt32 = 4
  /// The cluster map bit of a create: map every cluster to the pool (01 section 1.3).
  public static let mapAllClusters: UInt32 = 1 << 12
  public static let qosSlow: UInt32 = 0x000
  public static let qosFast: UInt32 = 0x200

  /// The handle word of command `command` for `pool`.
  public static func handle(_ command: UInt32, pool: Int) -> UInt32 { command | UInt32(pool) << 16 }
}

/// What a command did.
public enum ZhouyiCommandResult: Equatable, Sendable {
  case done
  /// The TSM set its failure flag (which is cleared).
  case failed
  /// A create's pool still read idle afterwards, or was not idle to begin with.
  case notCreated
  case alreadyExists
}

public enum ZhouyiPool {
  /// The wait after an abort (02 section 2.5.1).
  public static let abortWait: Int64 = 50_000

  /// Creates `pool` if it doesn't exist: only if its idle bit reads 1, and it must read 0 afterwards.
  public static func create<R: ZhouyiRegisterFile>(_ regs: R, pool: Int) -> ZhouyiCommandResult {
    let status = ZhouyiPoolRegister.base(pool) + ZhouyiPoolRegister.status
    guard regs.load32(status) & ZhouyiEvent.idle != 0 else { return .alreadyExists }
    regs.barrier()
    regs.store32(
      ZhouyiRegister.commandHandle, ZhouyiCommand.handle(ZhouyiCommand.create, pool: pool) | ZhouyiCommand.mapAllClusters)
    if ZhouyiBringUp.commandFailed(regs) { return .failed }
    return regs.load32(status) & ZhouyiEvent.idle == 0 ? .done : .notCreated
  }

  /// Destroys `pool`, and writes its interrupt enables again (02 section 2.5.1).
  public static func destroy<R: ZhouyiRegisterFile>(_ regs: R, pool: Int) -> ZhouyiCommandResult {
    regs.store32(ZhouyiRegister.commandAddressHigh, 0)
    regs.store32(ZhouyiRegister.commandAddressLow, 0)
    regs.store32(ZhouyiRegister.commandInfo, 0)
    regs.store32(ZhouyiRegister.commandHandle, ZhouyiCommand.handle(ZhouyiCommand.destroy, pool: pool))
    let failed = ZhouyiBringUp.commandFailed(regs)
    regs.store32(ZhouyiPoolRegister.base(pool) + ZhouyiPoolRegister.interruptControl, ZhouyiInterruptEnable.normal)
    return failed ? .failed : .done
  }

  /// Aborts `pool`, then waits 50 microseconds.
  public static func abort<R: ZhouyiRegisterFile, C: ZhouyiClock>(_ regs: R, pool: Int, clock: C) -> ZhouyiCommandResult {
    regs.store32(ZhouyiRegister.commandHandle, ZhouyiCommand.handle(ZhouyiCommand.abort, pool: pool))
    clock.pause(nanoseconds: abortWait)
    return ZhouyiBringUp.commandFailed(regs) ? .failed : .done
  }

  /// A dispatch whose head is the TCB at device address `head`, tagged `tag` (the low 16 bits of the job's id).
  /// The TCBs and everything they point to are written before this, and `barrier` orders them.
  public static func dispatch<R: ZhouyiRegisterFile>(
    _ regs: R, pool: Int, head: UInt64, tag: UInt16, qos: UInt32 = ZhouyiCommand.qosSlow
  ) -> ZhouyiCommandResult {
    regs.barrier()
    regs.store32(ZhouyiRegister.commandAddressHigh, UInt32(truncatingIfNeeded: head >> 32))
    regs.store32(ZhouyiRegister.commandAddressLow, UInt32(truncatingIfNeeded: head))
    regs.store32(ZhouyiRegister.commandInfo, UInt32(tag))
    regs.store32(ZhouyiRegister.commandHandle, ZhouyiCommand.handle(ZhouyiCommand.dispatch, pool: pool) | qos)
    return ZhouyiBringUp.commandFailed(regs) ? .failed : .done
  }

  /// A dispatch that continues the chain already given: the address registers are not written again.
  public static func dispatchContinue<R: ZhouyiRegisterFile>(
    _ regs: R, pool: Int, tag: UInt16, qos: UInt32 = ZhouyiCommand.qosSlow
  ) -> ZhouyiCommandResult {
    regs.barrier()
    regs.store32(ZhouyiRegister.commandInfo, UInt32(tag))
    regs.store32(ZhouyiRegister.commandHandle, ZhouyiCommand.handle(ZhouyiCommand.dispatch, pool: pool) | qos)
    return ZhouyiBringUp.commandFailed(regs) ? .failed : .done
  }
}

/// What a pool's interrupt reported (02 section 2.6).
public struct ZhouyiInterruptRecord: Equatable, Sendable {
  public var pool: Int
  public var status: UInt32
  public var signalCount: Int
  public var signalID: UInt32
  public var tcb: UInt32
  public var signalFlag: UInt32
  public var tick: UInt64
  /// The first failed command's tag, where the event was abnormal and the tag valid.
  public var badTag: UInt16?

  /// The event bits `[5:0]` (01 section 1.5.2).
  public var event: UInt32 { status & 0x3F }
  public var abnormal: Bool { status & ZhouyiEvent.abnormal != 0 }
  public var serious: Bool { status & ZhouyiEvent.serious != 0 }
  /// An exception signal: the hardware's or the software's (01 section 1.5.1).
  public var exceptionSignal: Bool { signalFlag >> 30 != 0 }
}

public enum ZhouyiInterrupt {
  /// Reads pool `pool`'s interrupt, or nil if it isn't this pool's (no bit of the 0xF1F group set).
  public static func read<R: ZhouyiRegisterFile>(_ regs: R, pool: Int) -> ZhouyiInterruptRecord? {
    let base = ZhouyiPoolRegister.base(pool)
    let status = regs.load32(base + ZhouyiPoolRegister.interruptStatus)
    guard status & ZhouyiEvent.worthHandling != 0 else { return nil }
    let signal = regs.load32(base + ZhouyiPoolRegister.signal)
    var record = ZhouyiInterruptRecord(
      pool: pool, status: status, signalCount: Int(signal >> 16), signalID: signal & 0x7FFF,
      tcb: regs.load32(base + ZhouyiPoolRegister.interruptTCB), signalFlag: regs.load32(base + ZhouyiPoolRegister.signalFlag),
      tick: 0, badTag: nil)
    record.tick = UInt64(regs.load32(ZhouyiRegister.tickHigh)) << 32 | UInt64(regs.load32(ZhouyiRegister.tickLow))
    if record.abnormal {
      let bad = regs.load32(base + ZhouyiPoolRegister.firstBadCommand)
      if bad & (1 << 31) != 0 { record.badTag = UInt16(truncatingIfNeeded: bad) }
      regs.store32(base + ZhouyiPoolRegister.firstBadCommand, 0)
    }
    return record
  }

  /// The words written to `CMD_POOL_STATUS` to acknowledge `event` (bits `[5:0]`), in order: a fault and its done
  /// arrive together, so a fault writes 0x08 then 0x01; else done, error, then exception, one bit; a signal's 0x20
  /// is last, after it was handled.
  public static func acknowledgements(event: UInt32) -> [UInt32] {
    var out: [UInt32] = []
    if event & ZhouyiEvent.fault != 0 {
      out = [ZhouyiEvent.fault, ZhouyiEvent.done]
    } else if event & ZhouyiEvent.done != 0 {
      out = [ZhouyiEvent.done]
    } else if event & ZhouyiEvent.error != 0 {
      out = [ZhouyiEvent.error]
    } else if event & ZhouyiEvent.exception != 0 {
      out = [ZhouyiEvent.exception]
    }
    if event & ZhouyiEvent.signal != 0 { out.append(ZhouyiEvent.signal) }
    return out
  }

  public static func acknowledge<R: ZhouyiRegisterFile>(_ regs: R, _ record: ZhouyiInterruptRecord) {
    for w in acknowledgements(event: record.event) {
      regs.store32(ZhouyiPoolRegister.base(record.pool) + ZhouyiPoolRegister.status, w)
    }
  }

  /// Whether the interrupt ends the job whose last task TCB is at `lastTCB` (an offset from the ASID 0 base), and
  /// whether it failed (02 section 2.6.2). A signal that isn't an exception ends no job.
  public static func match(_ record: ZhouyiInterruptRecord, lastTCB: UInt32) -> (ended: Bool, failed: Bool) {
    let failed = record.abnormal || record.exceptionSignal
    let atLast = record.tcb == lastTCB && record.event & (ZhouyiEvent.done | ZhouyiEvent.exception) != 0
    let ended = atLast || record.event & (ZhouyiEvent.error | ZhouyiEvent.fault) != 0 || record.exceptionSignal
    return (ended, ended && failed)
  }
}
