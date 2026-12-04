// SPDX-License-Identifier: BSD-3-Clause

// The job port's two rings (D208, D43): a submit ring the client fills and a completion ring the host fills,
// 64-byte little-endian records in the one ring's format, made by the client in one VMO and attached to the
// session's `io` node (Node's `attach`, D67). A tensor buffer is named by its index in the pool the client attached.
//
// A submit slot, 64 bytes:
//   0   kind (u32): 1 a job
//   4   flags (u32): 0
//   8   tag (u64): the client's, returned in the completion
//   16  the input buffers (4 x u32: a pool index, or 0xFFFFFFFF for none), in the model's order
//   32  the output buffers (4 x u32)
// A completion slot, 64 bytes:
//   0   kind (u32): 1 a job done
//   4   flags (u32): 0
//   8   tag (u64)
//   16  status (i32): 0, or the class's error
//   24  run time in microseconds (u64)
//   32  fence (u64): the timeline's value once the outputs are in memory (0 for a job that didn't end well)
//   40  the job's number in the session (u64)
// Every buffer a job names is the host's from the submit until the completion.

public enum AccelRing {
  public static let slotSize = 64
  /// "ACSQ" and "ACCQ", version 1.
  public static let submitFormat: UInt64 = 0x1_5153_4341
  public static let completionFormat: UInt64 = 0x1_5143_4341
  public static let kindJob: UInt32 = 1
  public static let none: UInt32 = 0xFFFF_FFFF
  /// The most tensors a job names on each side.
  public static let maxTensors = 4
}

/// What a port's `attach` carries, told apart by the bulk's own fields: a ring pair has slots, a buffer has a data
/// area and no slots, and the timeline has neither.
enum AccelAttach {
  case rings, buffer, timeline

  init(sqSlots: UInt32, cqSlots: UInt32, dataSize: UInt64) {
    self = sqSlots > 0 || cqSlots > 0 ? .rings : dataSize > 0 ? .buffer : .timeline
  }
}

enum SlotBytes {
  static func get32(_ b: [UInt8], _ at: Int) -> UInt32 {
    UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
  }

  static func get64(_ b: [UInt8], _ at: Int) -> UInt64 { UInt64(get32(b, at)) | UInt64(get32(b, at + 4)) << 32 }

  static func put(_ b: inout [UInt8], _ at: Int, _ v: UInt64, bytes: Int) {
    for i in 0..<bytes { b[at + i] = UInt8(truncatingIfNeeded: v >> UInt64(8 * i)) }
  }
}

public struct SubmitJob: Equatable, Sendable {
  public var kind: UInt32
  public var flags: UInt32
  public var tag: UInt64
  public var inputs: [UInt32]
  public var outputs: [UInt32]

  public init(kind: UInt32 = AccelRing.kindJob, flags: UInt32 = 0, tag: UInt64 = 0, inputs: [UInt32], outputs: [UInt32]) {
    self.kind = kind
    self.flags = flags
    self.tag = tag
    self.inputs = inputs
    self.outputs = outputs
  }

  /// A slot's 64 bytes as the job.
  public init(bytes b: [UInt8]) {
    kind = SlotBytes.get32(b, 0)
    flags = SlotBytes.get32(b, 4)
    tag = SlotBytes.get64(b, 8)
    inputs = (0..<AccelRing.maxTensors).map { SlotBytes.get32(b, 16 + 4 * $0) }
    outputs = (0..<AccelRing.maxTensors).map { SlotBytes.get32(b, 32 + 4 * $0) }
  }

  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: AccelRing.slotSize)
    SlotBytes.put(&b, 0, UInt64(kind), bytes: 4)
    SlotBytes.put(&b, 4, UInt64(flags), bytes: 4)
    SlotBytes.put(&b, 8, tag, bytes: 8)
    for i in 0..<AccelRing.maxTensors {
      SlotBytes.put(&b, 16 + 4 * i, UInt64(i < inputs.count ? inputs[i] : AccelRing.none), bytes: 4)
      SlotBytes.put(&b, 32 + 4 * i, UInt64(i < outputs.count ? outputs[i] : AccelRing.none), bytes: 4)
    }
    return b
  }
}

public struct JobCompletion: Equatable, Sendable {
  public var tag: UInt64
  public var status: Int32
  public var microseconds: UInt64
  public var fence: UInt64
  public var job: UInt64

  public init(tag: UInt64 = 0, status: Int32 = 0, microseconds: UInt64 = 0, fence: UInt64 = 0, job: UInt64 = 0) {
    self.tag = tag
    self.status = status
    self.microseconds = microseconds
    self.fence = fence
    self.job = job
  }

  /// A slot's 64 bytes as the completion, or nil if it isn't one.
  public init?(bytes b: [UInt8]) {
    guard SlotBytes.get32(b, 0) == AccelRing.kindJob else { return nil }
    tag = SlotBytes.get64(b, 8)
    status = Int32(bitPattern: SlotBytes.get32(b, 16))
    microseconds = SlotBytes.get64(b, 24)
    fence = SlotBytes.get64(b, 32)
    job = SlotBytes.get64(b, 40)
  }

  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: AccelRing.slotSize)
    SlotBytes.put(&b, 0, UInt64(AccelRing.kindJob), bytes: 4)
    SlotBytes.put(&b, 8, tag, bytes: 8)
    SlotBytes.put(&b, 16, UInt64(UInt32(bitPattern: status)), bytes: 4)
    SlotBytes.put(&b, 24, microseconds, bytes: 8)
    SlotBytes.put(&b, 32, fence, bytes: 8)
    SlotBytes.put(&b, 40, job, bytes: 8)
    return b
  }
}
