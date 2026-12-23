// The panic quiesce list (D196): the register writes that stop each device,
// handed to the kernel ahead of a panic so that the panic can replay them
// with nothing from user space. This file is the list's format, the checks a
// registration passes, the store, and the replay; the kernel supplies a
// `QuiesceWorld` (the resource check, the register mappings, the clock),
// and the host tests supply a model of one.
//
// Nothing here allocates: the store is memory the caller gives, the replay
// takes no lock, and every loop is bounded by the limits below.

/// What an operation does.
public enum QuiesceKind: UInt8, Sendable {
  /// Stores `value`.
  case write = 1
  /// Reads, then stores `(old & ~mask) | (value & mask)`: a register with other
  /// bits that matter (a PCI function's command register).
  case update = 2
  /// Reads until `(read & mask) == value`, up to `timeoutMicros`.
  case poll = 3
}

/// One operation: croi_quiesce_op_t (system/sys/host/abi/include/power.h), 32 bytes.
public struct QuiesceOp: Equatable, Sendable {
  public var kind: UInt8
  /// 1, 2, 4 or 8 bytes: one access of this width, aligned.
  public var width: UInt8
  public var reserved: UInt16
  /// Poll only: how long to wait, at most `QuiesceLimits.pollMicros`.
  public var timeoutMicros: UInt32
  /// A physical address of a device register.
  public var address: UInt64
  public var mask: UInt64
  public var value: UInt64

  public init(kind: UInt8, width: UInt8, reserved: UInt16 = 0, timeoutMicros: UInt32 = 0, address: UInt64, mask: UInt64 = 0,
              value: UInt64) {
    self.kind = kind
    self.width = width
    self.reserved = reserved
    self.timeoutMicros = timeoutMicros
    self.address = address
    self.mask = mask
    self.value = value
  }

  public init() { self.init(kind: 0, width: 0, address: 0, value: 0) }
}

/// The bounds. A panic replays the whole list, so its worst case is the sum of
/// these, and registration refuses what would pass them.
public enum QuiesceLimits {
  /// Operations in one set (one device's).
  public static let opsPerSet = 8
  /// Sets at once: one per PCI function and per platform device.
  public static let sets = 128
  /// One poll's longest wait, and the longest all the polls together may wait.
  public static let pollMicros: UInt32 = 1_000
  public static let totalPollMicros: UInt32 = 20_000
  public static let page: UInt64 = 4096
}

public enum QuiesceError: Error, Equatable, Sendable {
  /// A kind that isn't write, update or poll, or a reserved field that isn't 0.
  case badOp
  /// A width that isn't 1, 2, 4 or 8, or an address not aligned to it, or one
  /// that crosses a page.
  case badAccess
  /// A value or mask wider than the access, a value a mask doesn't cover, or a
  /// timeout where it doesn't belong or past the limit.
  case badValue
  /// More operations than a set holds.
  case tooManyOps
  /// No room: the sets are all in use.
  case full
  /// The polls together would wait longer than the limit.
  case pollBudget
  /// An address the registrant's resource doesn't grant.
  case notGranted
  /// The mapping of a register failed.
  case noMapping
}

/// What a panic's replay did.
public struct QuiesceReport: Equatable, Sendable {
  public var sets = 0
  public var writes = 0
  public var polls = 0
  public var timedOut = 0
  public init() {}
}

/// What the list needs from the machine.
public protocol QuiesceWorld {
  /// Whether the registrant's resource grants `size` bytes at `address`.
  func grants(_ address: UInt64, _ size: UInt64) -> Bool
  /// Maps the page at `page` (a physical address) for the replay's accesses; the
  /// virtual address of its first byte, or nil.
  mutating func map(page: UInt64) -> UInt?
  mutating func unmap(_ virtual: UInt)
  func load(_ virtual: UInt, width: Int) -> UInt64
  func store(_ virtual: UInt, width: Int, _ value: UInt64)
  /// A clock in nanoseconds that runs in a panic (no lock, no allocation).
  func now() -> UInt64
  /// Orders the stores before what follows: the jump.
  func barrier()
}

/// A set of operations (one device's): published by `active`, which is stored
/// last, so a panic that stops a CPU mid-registration replays whole sets only.
public struct QuiesceSet {
  public var active: UInt32 = 0
  public var key: UInt32 = 0
  public var count: UInt32 = 0
  public var pollMicros: UInt32 = 0
  public var ops = InlineArray<8, QuiesceOp>(repeating: QuiesceOp())
  /// Each operation's register, mapped.
  public var registers = InlineArray<8, UInt>(repeating: 0)
  public init() {}
}

/// The list: `sets + 1` slots (a replacement is made beside the set it
/// replaces), in memory the caller owns.
@safe public struct QuiesceList: ~Copyable {
  private let slots: UnsafeMutablePointer<QuiesceSet>
  public static var slotCount: Int { QuiesceLimits.sets + 1 }
  public static var bytes: Int { slotCount * MemoryLayout<QuiesceSet>.stride }

  /// `storage` must be zeroed, at least `bytes` long, and outlive the list.
  @unsafe public init(storage: UnsafeMutableRawPointer) {
    unsafe slots = storage.bindMemory(to: QuiesceSet.self, capacity: Self.slotCount)
  }

  /// The checks one operation passes before it is believed.
  public static func check<W: QuiesceWorld>(_ op: QuiesceOp, world: borrowing W) throws(QuiesceError) {
    guard let kind = QuiesceKind(rawValue: op.kind), op.reserved == 0 else { throw .badOp }
    let width = UInt64(op.width)
    guard op.width == 1 || op.width == 2 || op.width == 4 || op.width == 8,
          op.address & (width - 1) == 0, (op.address & (QuiesceLimits.page - 1)) + width <= QuiesceLimits.page else {
      throw .badAccess
    }
    let limit: UInt64 = width == 8 ? UInt64.max : (1 << (width * 8)) - 1
    guard op.value <= limit, op.mask <= limit else { throw .badValue }
    switch kind {
    case .write:
      guard op.mask == 0, op.timeoutMicros == 0 else { throw .badValue }
    case .update:
      guard op.mask != 0, op.value & ~op.mask == 0, op.timeoutMicros == 0 else { throw .badValue }
    case .poll:
      guard op.mask != 0, op.value & ~op.mask == 0, op.timeoutMicros > 0, op.timeoutMicros <= QuiesceLimits.pollMicros else {
        throw .badValue
      }
    }
    guard world.grants(op.address, width) else { throw .notGranted }
  }

  private func index(of key: UInt32) -> Int? {
    for i in 0..<Self.slotCount where unsafe slots[i].active != 0 && slots[i].key == key { return i }
    return nil
  }

  /// The sets in use, and the polls' waits together, leaving out `key`'s.
  private func usage(except key: UInt32) -> (sets: Int, polls: UInt32) {
    var sets = 0
    var polls: UInt32 = 0
    for i in 0..<Self.slotCount where unsafe slots[i].active != 0 && slots[i].key != key {
      sets += 1
      polls += unsafe slots[i].pollMicros
    }
    return (sets, polls)
  }

  /// Makes `key`'s set `ops` (replacing the one it has; none removes it). All or
  /// nothing: a refusal leaves the old set as it was. The new set is complete
  /// and published before the old one goes, so a panic at any point replays
  /// one of them whole (the operations are repeatable).
  public mutating func set<W: QuiesceWorld>(key: UInt32, ops: Span<QuiesceOp>, world: inout W) throws(QuiesceError) {
    guard ops.count <= QuiesceLimits.opsPerSet else { throw .tooManyOps }
    var polls: UInt32 = 0
    for i in 0..<ops.count {
      try Self.check(ops[i], world: world)
      if ops[i].kind == QuiesceKind.poll.rawValue { polls += ops[i].timeoutMicros }
    }
    let old = index(of: key)
    if ops.count > 0 {
      let used = usage(except: key)
      guard used.sets < QuiesceLimits.sets else { throw .full }
      guard used.polls + polls <= QuiesceLimits.totalPollMicros else { throw .pollBudget }
      var free = -1
      for i in 0..<Self.slotCount where unsafe slots[i].active == 0 {
        free = i
        break
      }
      guard free >= 0 else { throw .full }
      var set = QuiesceSet()
      set.key = key
      set.count = UInt32(ops.count)
      set.pollMicros = polls
      for i in 0..<ops.count {
        set.ops[i] = ops[i]
        let page = ops[i].address & ~(QuiesceLimits.page - 1)
        guard let virtual = world.map(page: page) else {
          for j in 0..<i { world.unmap(set.registers[j] & ~UInt(QuiesceLimits.page - 1)) }
          throw .noMapping
        }
        set.registers[i] = virtual + UInt(ops[i].address - page)
      }
      set.active = 0
      unsafe slots[free] = set
      world.barrier()
      unsafe slots[free].active = 1
      world.barrier()
    }
    if let old {
      unsafe slots[old].active = 0
      world.barrier()
      for i in 0..<Int(unsafe slots[old].count) {
        world.unmap(unsafe slots[old].registers[i] & ~UInt(QuiesceLimits.page - 1))
      }
      unsafe slots[old] = QuiesceSet()
    }
  }

  /// The sets and operations in use.
  public var counts: (sets: Int, ops: Int) {
    var sets = 0, ops = 0
    for i in 0..<Self.slotCount where unsafe slots[i].active != 0 {
      sets += 1
      ops += Int(unsafe slots[i].count)
    }
    return (sets, ops)
  }

  /// The panic's replay: every active set's operations, in slot order and each
  /// set's in its own order, taking no lock and allocating nothing. A poll that
  /// times out is counted and the replay goes on: what can be stopped is.
  public func replay<W: QuiesceWorld>(world: borrowing W) -> QuiesceReport {
    var report = QuiesceReport()
    for i in 0..<Self.slotCount where unsafe slots[i].active != 0 {
      report.sets += 1
      for j in 0..<Int(unsafe slots[i].count) {
        let op = unsafe slots[i].ops[j]
        let register = unsafe slots[i].registers[j]
        let width = Int(op.width)
        switch QuiesceKind(rawValue: op.kind) {
        case .write:
          world.store(register, width: width, op.value)
          report.writes += 1
        case .update:
          let old = world.load(register, width: width)
          world.store(register, width: width, (old & ~op.mask) | (op.value & op.mask))
          report.writes += 1
        case .poll:
          report.polls += 1
          let deadline = world.now() &+ UInt64(op.timeoutMicros) &* 1000
          var done = false
          while true {
            if world.load(register, width: width) & op.mask == op.value {
              done = true
              break
            }
            if world.now() >= deadline { break }
          }
          if !done { report.timedOut += 1 }
        case nil:
          break
        }
      }
    }
    world.barrier()
    return report
  }
}
