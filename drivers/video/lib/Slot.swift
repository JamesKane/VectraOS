// SPDX-License-Identifier: BSD-3-Clause

// A port's two rings (D207 point 2, D43): a submit ring the client fills and
// a completion ring the host fills, 64-byte little-endian records in the
// one ring's format. The rings are made by the client in one VMO and
// attached to the port's node (Node's `attach`, D67); a buffer is named by
// its index in the pool the client registered.
//
// A submit slot, 64 bytes:
//   0   kind (u32): 1 a buffer, 2 a parameter
//   4   flags (u32)
//   8   tag (u64): a timestamp the host copies from input to output
//   16  buffer (u32): the pool index
//   20  parameter id (u32), for a parameter
//   24  offset (u32), 28 length (u32): the part of the buffer
//   32  parameter value (u64)
// A completion slot, 64 bytes:
//   0   kind (u32): 1 a buffer returned
//   4   flags (u32)
//   8   tag (u64)
//   16  buffer (u32), 20 status (i32: 0, or the class's error)
//   24  offset (u32), 28 length (u32): what the buffer now holds
//   32  fence (u64): the timeline's value once its data is in memory
//   40  the frame's descriptor: format (u32), width (u16), height (u16),
//       stride 0 (u32), offset 1 (u32), stride 1 (u32), allocated height (u16)

public enum VideoRing {
  public static let slotSize = 64
  /// "VPSQ" and "VPCQ", version 1.
  public static let submitFormat: UInt64 = 0x1_5153_5056
  public static let completionFormat: UInt64 = 0x1_5143_5056
  public static let kindBuffer: UInt32 = 1
  public static let kindParameter: UInt32 = 2
}

/// What a port's `attach` carries, told apart by the bulk's own fields: a
/// ring pair has slots, a pool buffer has a data area and no slots, and the
/// timeline has neither.
public enum VideoAttach {
  /// `sqSlots` and `cqSlots` set: the rings, at the start of `memory`.
  public static let rings = 1
  /// No slots, `dataSize` set: `memory` is one more buffer of the pool.
  public static let buffer = 2
  /// No slots, no data area: `serverBell` is the timeline counter the host adds to.
  public static let timeline = 3
}

/// Little-endian fields of a slot's 64 bytes.
enum SlotBytes {
  static func get32(_ b: [UInt8], _ at: Int) -> UInt32 {
    UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
  }

  static func get64(_ b: [UInt8], _ at: Int) -> UInt64 { UInt64(get32(b, at)) | UInt64(get32(b, at + 4)) << 32 }

  static func get16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) | UInt16(b[at + 1]) << 8 }

  static func put(_ b: inout [UInt8], _ at: Int, _ v: UInt64, bytes: Int) {
    for i in 0..<bytes { b[at + i] = UInt8(truncatingIfNeeded: v >> UInt64(8 * i)) }
  }
}

public struct SubmitSlot: Equatable, Sendable {
  public var kind: UInt32
  public var flags: UInt32
  public var tag: UInt64
  public var buffer: UInt32
  public var parameter: UInt32
  public var offset: UInt32
  public var length: UInt32
  public var value: UInt64

  public init(kind: UInt32 = VideoRing.kindBuffer, flags: UInt32 = 0, tag: UInt64 = 0, buffer: UInt32 = 0,
              parameter: UInt32 = 0, offset: UInt32 = 0, length: UInt32 = 0, value: UInt64 = 0) {
    self.kind = kind
    self.flags = flags
    self.tag = tag
    self.buffer = buffer
    self.parameter = parameter
    self.offset = offset
    self.length = length
    self.value = value
  }

  /// A slot's 64 bytes as the slot.
  public init(bytes b: [UInt8]) {
    kind = SlotBytes.get32(b, 0)
    flags = SlotBytes.get32(b, 4)
    tag = SlotBytes.get64(b, 8)
    buffer = SlotBytes.get32(b, 16)
    parameter = SlotBytes.get32(b, 20)
    offset = SlotBytes.get32(b, 24)
    length = SlotBytes.get32(b, 28)
    value = SlotBytes.get64(b, 32)
  }

  /// The slot's 64 bytes.
  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: VideoRing.slotSize)
    SlotBytes.put(&b, 0, UInt64(kind), bytes: 4)
    SlotBytes.put(&b, 4, UInt64(flags), bytes: 4)
    SlotBytes.put(&b, 8, tag, bytes: 8)
    SlotBytes.put(&b, 16, UInt64(buffer), bytes: 4)
    SlotBytes.put(&b, 20, UInt64(parameter), bytes: 4)
    SlotBytes.put(&b, 24, UInt64(offset), bytes: 4)
    SlotBytes.put(&b, 28, UInt64(length), bytes: 4)
    SlotBytes.put(&b, 32, value, bytes: 8)
    return b
  }
}

public struct Completion: Equatable, Sendable {
  public var flags: UInt32
  public var tag: UInt64
  public var buffer: UInt32
  public var status: Int32
  public var offset: UInt32
  public var length: UInt32
  public var fence: UInt64
  public var frame: FrameDescriptor?

  public init(flags: UInt32 = 0, tag: UInt64 = 0, buffer: UInt32 = 0, status: Int32 = 0, offset: UInt32 = 0,
              length: UInt32 = 0, fence: UInt64 = 0, frame: FrameDescriptor? = nil) {
    self.flags = flags
    self.tag = tag
    self.buffer = buffer
    self.status = status
    self.offset = offset
    self.length = length
    self.fence = fence
    self.frame = frame
  }

  /// A slot's 64 bytes as the completion, or nil if it isn't one.
  public init?(bytes b: [UInt8]) {
    guard SlotBytes.get32(b, 0) == VideoRing.kindBuffer else { return nil }
    flags = SlotBytes.get32(b, 4)
    tag = SlotBytes.get64(b, 8)
    buffer = SlotBytes.get32(b, 16)
    status = Int32(bitPattern: SlotBytes.get32(b, 20))
    offset = SlotBytes.get32(b, 24)
    length = SlotBytes.get32(b, 28)
    fence = SlotBytes.get64(b, 32)
    if let format = FrameFormat(rawValue: SlotBytes.get32(b, 40)) {
      frame = FrameDescriptor(format: format, width: SlotBytes.get16(b, 44), height: SlotBytes.get16(b, 46),
                              stride0: SlotBytes.get32(b, 48), offset1: SlotBytes.get32(b, 52),
                              stride1: SlotBytes.get32(b, 56), allocatedHeight: SlotBytes.get16(b, 60))
    } else {
      frame = nil
    }
  }

  /// The completion's 64 bytes.
  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: VideoRing.slotSize)
    SlotBytes.put(&b, 0, UInt64(VideoRing.kindBuffer), bytes: 4)
    SlotBytes.put(&b, 4, UInt64(flags), bytes: 4)
    SlotBytes.put(&b, 8, tag, bytes: 8)
    SlotBytes.put(&b, 16, UInt64(buffer), bytes: 4)
    SlotBytes.put(&b, 20, UInt64(UInt32(bitPattern: status)), bytes: 4)
    SlotBytes.put(&b, 24, UInt64(offset), bytes: 4)
    SlotBytes.put(&b, 28, UInt64(length), bytes: 4)
    SlotBytes.put(&b, 32, fence, bytes: 8)
    if let f = frame {
      SlotBytes.put(&b, 40, UInt64(f.format.rawValue), bytes: 4)
      SlotBytes.put(&b, 44, UInt64(f.width), bytes: 2)
      SlotBytes.put(&b, 46, UInt64(f.height), bytes: 2)
      SlotBytes.put(&b, 48, UInt64(f.stride0), bytes: 4)
      SlotBytes.put(&b, 52, UInt64(f.offset1), bytes: 4)
      SlotBytes.put(&b, 56, UInt64(f.stride1), bytes: 4)
      SlotBytes.put(&b, 60, UInt64(f.allocatedHeight), bytes: 2)
    }
    return b
  }
}

/// The class's error numbers: a completion's status, an `error` event's code.
public enum VideoError {
  /// A slot the host refused: a buffer index outside the pool, a buffer the
  /// host already holds, a range outside the buffer, a parameter on the wrong
  /// ring.
  public static let badSlot: Int32 = 1
  /// A bitstream the codec can't decode.
  public static let corrupt: Int32 = 2
  /// What the session's codec or engine doesn't do.
  public static let unsupported: Int32 = 3
  /// An output buffer too small for what the codec made.
  public static let tooSmall: Int32 = 4
  /// The engine failed, or couldn't take a buffer.
  public static let engine: Int32 = 5
}
