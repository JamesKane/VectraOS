// SPDX-License-Identifier: BSD-3-Clause

// Task control blocks (zhouyi-npu 02 section 2.4) and the hold TCB that ends a
// job's chain (section 2.5.2): 128 little-endian bytes each. Only the fields
// the spec gives are named; every other byte stays what the caller put there.
//
// The layout of the init and task TCBs and of the interrupt word was checked
// against Arm China's Compass user-mode driver (tcb.h and job_v3.cpp,
// Apache-2.0, Copyright (C) 2023-2025 Arm Technology (China) Co. Ltd.), which
// builds the same TCBs; the code here is our own and copies none of it.

public struct ZhouyiTCB: Equatable, Sendable {
  public static let size = 128

  /// The 16-byte stub of NPU code the hold TCB runs, byte for byte as the spec gives it (02 section 2.5.2).
  public static let stub: [UInt8] = [
    0x00, 0x80, 0x4F, 0x01, 0xFF, 0x7F, 0x0C, 0x40, 0xFF, 0x7F, 0x0C, 0x40, 0xFF, 0x7F, 0x0C, 0x40,
  ]
  /// Where the stub lies in the hold TCB's buffer.
  public static let stubOffset = 256

  /// Field offsets (02 sections 2.4.1 and 2.4.2).
  public enum Field {
    public static let flag = 0
    public static let next = 4
    public static let loopCount = 8
    public static let startPC = 12
    public static let interrupt = 16
    public static let tcbPointer = 108
    public static let stack = 52
    public static let rodata = 56
    public static let privateData = 60
    public static let constants = 64
    public static let printf = 68
  }

  public enum Flag {
    public static let task: UInt32 = 1
    /// The dependency bits of a group's first task: on the groups just before it, or on all before it.
    public static let dependImmediate: UInt32 = 1 << 4
    public static let dependAll: UInt32 = 2 << 4
    public static let groupEnd: UInt32 = 0x40
    public static let gridEnd: UInt32 = 0x80
  }

  public var bytes: [UInt8]

  public init() { bytes = [UInt8](repeating: 0, count: ZhouyiTCB.size) }
  public init(bytes: [UInt8]) {
    precondition(bytes.count == ZhouyiTCB.size)
    self.bytes = bytes
  }

  public func word(_ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
  }

  public mutating func set(_ offset: Int, _ value: UInt32) {
    for i in 0..<4 { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> UInt32(8 * i)) }
  }

  public mutating func set16(_ offset: Int, _ value: UInt16) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
  }

  public var flag: UInt32 { word(Field.flag) }
  public var next: UInt32 { word(Field.next) }
  public var startPC: UInt32 { word(Field.startPC) }
  public var tcbPointer: UInt32 { word(Field.tcbPointer) }
  public var interrupt: UInt32 { word(Field.interrupt) }

  /// The hold TCB for a job whose last task TCB is `last` (02 section 2.5.2 step 2): a copy of it with `flag` the
  /// task type and group end only, the interrupt's bit 8 clear, no next link, `spc` the stub's offset from the ASID 0
  /// base and `tcbp` the hold TCB's own.
  public static func hold(copying last: ZhouyiTCB, startPC: UInt32, tcbPointer: UInt32) -> ZhouyiTCB {
    var t = last
    t.set(Field.flag, Flag.task | Flag.groupEnd)
    t.set(Field.interrupt, t.interrupt & ~(1 << 8))
    t.set(Field.next, 0)
    t.set(Field.startPC, startPC)
    t.set(Field.tcbPointer, tcbPointer)
    return t
  }
}

/// An address as the TCBs hold it: a 32-bit offset from the ASID 0 base (02 section 2.4.2).
public func zhouyiOffset(_ address: UInt64, base: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: address &- base) }

// MARK: - A job's chain

/// The bits of a task TCB's `interrupt` word: the pool status events (01 section 1.5), the TEC level (bit 8, 02
/// section 2.4.2) and the core and cluster levels, which `CMD_POOL_INTR_CTRL` enables in the same positions.
public enum ZhouyiTCBInterrupt {
  public static let done: UInt32 = 1 << 0
  public static let exception: UInt32 = 1 << 2
  public static let fault: UInt32 = 1 << 3
  public static let error: UInt32 = 1 << 4
  public static let signal: UInt32 = 1 << 5
  public static let tec: UInt32 = 1 << 8
  public static let core: UInt32 = 1 << 9
  public static let cluster: UInt32 = 1 << 10
  /// done, exception, fault, error and signal.
  public static let events: UInt32 = 0x3D
}

extension ZhouyiTCB {
  /// The ASID control bits in the low word of an ASID's base: read enable, write enable, a size code of 0.
  public static let asidReadWrite: UInt32 = (1 << 6) | (1 << 5)
  /// The segment MMU TCB's control word with the remap and its sharing enabled, and its memory control.
  public static let segmentMMUControl: UInt32 = (1 << 5) | (1 << 4) | 1

  /// The init TCB of a grid (type 0, 02 section 2.4.3): `next` the first task TCB, the flag's bits `[20:16]` set to
  /// `(1 << segmentMMUCount) - 1` (what that field means is not known: 0 and 3 are the values the board takes), the
  /// grid's id in the high half of its word at 20, and ASID 0 at `asid0` with read and write enabled. GM control and its regions are 0.
  public static func gridInit(next: UInt32, segmentMMUCount: Int, gridID: UInt16, asid0: UInt64, asid1: UInt64? = nil, asidSize: UInt32 = 0) -> ZhouyiTCB {
    var t = ZhouyiTCB()
    t.set(Field.flag, ((UInt32(1) << UInt32(segmentMMUCount)) - 1) << 16)
    t.set(Field.next, next)
    t.set(20, UInt32(gridID) << 16)
    t.set(48, UInt32(truncatingIfNeeded: asid0) | asidReadWrite | (asidSize & 0x1F))
    t.set(52, UInt32(truncatingIfNeeded: asid0 >> 32))
    if let asid1 {
      t.set(56, UInt32(truncatingIfNeeded: asid1) | asidReadWrite)
      t.set(60, UInt32(truncatingIfNeeded: asid1 >> 32))
    }
    return t
  }

  /// A segment MMU configuration TCB for one core (02 section 2.4.4) that leaves addresses as they are.
  public static func segmentMMU() -> ZhouyiTCB {
    var t = ZhouyiTCB()
    t.set(24, segmentMMUControl)
    return t
  }


  /// Task `index` of `count` in a group on core `core` (02 section 2.4.2; its fields as Arm China's user-mode driver
  /// sets them for a task of a one-grid, one-group job): type task, the events enabled to interrupt, a grid of one
  /// group and a group of `count` tasks, `spc` and `tcbp` as given (offsets from the ASID 0 base), and `next` the
  /// device address's low 32 bits of the TCB that follows (0 at the chain's end). The group's last task ends the
  /// group and also enables the core-level and cluster-level interrupts. Every other field is 0.
  public static func task(
    index: Int, count: Int, next: UInt32, startPC: UInt32, tcbPointer: UInt32, gridID: UInt16, core: UInt16 = 0, eventsOnly: Bool = false
  ) -> ZhouyiTCB {
    var t = ZhouyiTCB()
    var flag = Flag.task
    var interrupt = ZhouyiTCBInterrupt.events
    if index == count - 1 {
      flag |= Flag.groupEnd
      if !eventsOnly { interrupt |= ZhouyiTCBInterrupt.core | ZhouyiTCBInterrupt.cluster }
    }
    t.set(Field.flag, flag)
    t.set(Field.next, next)
    t.set(Field.startPC, startPC)
    t.set(Field.interrupt, interrupt)
    t.set16(20, core)  // group id
    t.set16(22, gridID)
    t.set16(26, UInt16(index))  // task id
    for o in [28, 30, 32] { t.set16(o, 1) }  // grid dimensions
    t.set16(34, UInt16(count))  // group dimensions
    t.set16(36, 1)
    t.set16(38, 1)
    t.set16(40, 1)  // group id x
    t.set16(46, UInt16(index))  // task id x
    t.set(Field.tcbPointer, tcbPointer)
    return t
  }
}

/// One no-op job laid out in memory at `address` (a multiple of 4 KiB), whose addresses are offsets from
/// `asid0Base`: its init TCB, one segment MMU TCB, a group of `tasks` task TCBs that run the stub, and the hold TCB
/// that ends the chain with the stub in its buffer (02 section 2.5.2). The job's head is its init TCB.
public struct ZhouyiNoopJob: Equatable, Sendable {
  public static let initOffset = 0
  public static let segmentMMUOffset = 128


  public let address: UInt64
  public let asid0Base: UInt64
  public let gridID: UInt16
  public let tasks: Int
  public let variant: ZhouyiJobVariant

  public init(address: UInt64, asid0Base: UInt64, gridID: UInt16, tasks: Int = 4, variant: ZhouyiJobVariant = ZhouyiJobVariant()) {
    precondition(tasks >= 1 && tasks <= 8)
    self.address = address
    self.asid0Base = asid0Base
    self.gridID = gridID
    self.tasks = tasks
    self.variant = variant
  }

  /// The segment MMU TCBs after the init TCB: one for each pair of cores the job names.
  public var segmentMMUTCBs: Int { (variant.segmentMMUCores + 1) / 2 }
  /// The first task TCB, after the init TCB and its segment MMU TCBs (at least one slot is kept).
  public var firstTaskOffset: Int { ZhouyiTCB.size * (1 + max(1, segmentMMUTCBs)) }
  public var holdOffset: Int { firstTaskOffset + tasks * ZhouyiTCB.size }
  /// The stub lies 256 bytes into the hold TCB's buffer.
  public var stubOffset: Int { holdOffset + ZhouyiTCB.stubOffset }
  /// Bytes the job uses from `address`.
  public var size: Int { stubOffset + ZhouyiTCB.stub.count }
  public func taskOffset(_ i: Int) -> Int { firstTaskOffset + i * ZhouyiTCB.size }

  func offset(_ o: Int) -> UInt32 { zhouyiOffset(address + UInt64(o), base: asid0Base) }
  func low(_ o: Int) -> UInt32 { UInt32(truncatingIfNeeded: address + UInt64(o)) }

  /// The head TCB's device address: where a dispatch with a new head points.
  public var head: UInt64 { address + UInt64(variant.headIsTask ? taskOffset(0) : ZhouyiNoopJob.initOffset) }
  /// The last task TCB as the interrupt's TCB pointer reports it.
  public var lastTaskPointer: UInt32 { offset(taskOffset(tasks - 1)) }
  /// The hold TCB's own pointer, as a done it raises would report it.
  public var holdPointer: UInt32 { offset(holdOffset) }
  /// The hold TCB's `next` word, as an offset from `address`: where a chain goes on from this job.
  public var holdNextOffset: Int { holdOffset + ZhouyiTCB.Field.next }

  /// The job's bytes, from `address`.
  public func image() -> [UInt8] {
    var out = [UInt8](repeating: 0, count: size)
    func put(_ t: ZhouyiTCB, at o: Int) { for i in 0..<ZhouyiTCB.size { out[o + i] = t.bytes[i] } }
    put(
      ZhouyiTCB.gridInit(
        next: low(taskOffset(0)), segmentMMUCount: variant.flagCount ?? segmentMMUTCBs, gridID: gridID, asid0: asid0Base,
        asidSize: variant.asidSize),
      at: ZhouyiNoopJob.initOffset)
    for j in 0..<segmentMMUTCBs {
      var t = ZhouyiTCB.segmentMMU()
      // Core 2j fills the TCB's first 40-byte slot (offset 24), core 2j + 1 its second (offset 88).
      if 2 * j + 1 < variant.segmentMMUCores { t.set(88, ZhouyiTCB.segmentMMUControl) }
      put(t, at: ZhouyiNoopJob.segmentMMUOffset + j * ZhouyiTCB.size)
    }
    var last = ZhouyiTCB()
    for i in 0..<tasks {
      // Each task goes on to the next; the last ends the chain here, and the hold TCB is linked after it below.
      let t = ZhouyiTCB.task(
        index: i, count: tasks, next: i == tasks - 1 ? (variant.hold ? low(holdOffset) : 0) : low(taskOffset(i + 1)),
        startPC: offset(stubOffset), tcbPointer: offset(taskOffset(i)), gridID: gridID, eventsOnly: variant.eventsOnly)
      put(t, at: taskOffset(i))
      last = t
    }
    put(ZhouyiTCB.hold(copying: last, startPC: offset(stubOffset), tcbPointer: offset(holdOffset)), at: holdOffset)
    for (i, b) in ZhouyiTCB.stub.enumerated() { out[stubOffset + i] = b }
    return out
  }
}

/// How a no-op job differs from the layout Arm China's user-mode driver builds, for finding which part the hardware
/// takes: the default is that layout.
public struct ZhouyiJobVariant: Equatable, Sendable {
  /// The hold TCB after the last task (02 section 2.5.2).
  public var hold = true
  /// The cores whose segment MMU TCBs follow the init TCB, as the user-mode driver writes them (0: none, the default).
  public var segmentMMUCores = 0
  /// The count `gridInit` makes the flag's `[20:16]` from, where it differs from the number of those TCBs (a probe).
  public var flagCount: Int?
  /// A dispatch whose head is the first task TCB, with no init TCB before it.
  public var headIsTask = false
  /// The size code in ASID 0's control bits.
  public var asidSize: UInt32 = 0
  /// The last task enables only the events, not the core and cluster levels.
  public var eventsOnly = false

  public init() {}
}
