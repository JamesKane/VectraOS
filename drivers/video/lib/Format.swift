// SPDX-License-Identifier: BSD-3-Clause

// The video class's vocabulary (D207): a session's direction, the frame
// formats a codec takes or gives, a frame's descriptor and the flags a slot
// carries. Pure values, no kernel.

/// Which way a session runs: bitstream to frames, or frames to bitstream.
public enum VideoDirection: UInt8, Sendable {
  case decode = 1
  case encode = 2

  public var name: String { self == .decode ? "dec" : "enc" }

  public static func named(_ s: String) -> VideoDirection? {
    VideoText.same(s, "dec") ? .decode : VideoText.same(s, "enc") ? .encode : nil
  }
}

/// A frame's pixel format. The class offers the engine's own formats, never
/// only those the display scans out (D207).
public enum FrameFormat: UInt32, Sendable {
  case nv12 = 1
  case p010 = 2
  case afbcNV12 = 3

  public static let all: [FrameFormat] = [.nv12, .p010, .afbcNV12]

  public var name: String {
    switch self {
    case .nv12: "nv12"
    case .p010: "p010"
    case .afbcNV12: "afbc-nv12"
    }
  }

  public static func named(_ s: String) -> FrameFormat? {
    for f in all where VideoText.same(f.name, s) { return f }
    return nil
  }

  /// The bytes of a `width` by `height` frame in this format with no
  /// padding (even sizes), or nil where the size isn't a function of the
  /// picture: AFBC's, which the engine reports.
  public func frameBytes(width: Int, height: Int) -> Int? {
    guard width > 0, height > 0, width & 1 == 0, height & 1 == 0, width <= 65536, height <= 65536 else { return nil }
    switch self {
    case .nv12: return width * height * 3 / 2
    case .p010: return width * height * 3
    case .afbcNV12: return nil
    }
  }
}

/// What a completion says of a frame (D207 point 3): its format, the visible
/// size, the first plane's stride, where the second plane starts and its
/// stride, and the allocated height. 28 bytes in a slot.
public struct FrameDescriptor: Equatable, Sendable {
  public var format: FrameFormat
  public var width: UInt16
  public var height: UInt16
  public var stride0: UInt32
  public var offset1: UInt32
  public var stride1: UInt32
  public var allocatedHeight: UInt16

  public init(format: FrameFormat, width: UInt16, height: UInt16, stride0: UInt32, offset1: UInt32, stride1: UInt32,
              allocatedHeight: UInt16) {
    self.format = format
    self.width = width
    self.height = height
    self.stride0 = stride0
    self.offset1 = offset1
    self.stride1 = stride1
    self.allocatedHeight = allocatedHeight
  }

  /// The descriptor of an unpadded NV12 or P010 frame.
  public static func packed(_ format: FrameFormat, width: Int, height: Int) -> FrameDescriptor? {
    guard format != .afbcNV12, format.frameBytes(width: width, height: height) != nil else { return nil }
    let stride = UInt32(format == .p010 ? width * 2 : width)
    return FrameDescriptor(format: format, width: UInt16(width), height: UInt16(height), stride0: stride,
                           offset1: stride * UInt32(height), stride1: stride, allocatedHeight: UInt16(height))
  }
}

/// A slot's flags (D207 point 2).
public enum VideoFlags {
  /// The last buffer of the stream.
  public static let endOfStream: UInt32 = 1
  /// A sync point: an encoder's key frame.
  public static let sync: UInt32 = 2
  /// Parameter data (a decoder's SPS and PPS), no picture.
  public static let config: UInt32 = 4
  /// The buffer holds a whole frame's data.
  public static let endOfFrame: UInt32 = 8
  /// The data is damaged.
  public static let corrupt: UInt32 = 16
  /// The host gave the buffer back unused (a flush, a close, a refusal).
  public static let rejected: UInt32 = 32
  /// The engine still uses the frame as a reference: the client reads it and returns it, and nothing writes it before.
  public static let reference: UInt32 = 64
  /// A frame decoded but not to be shown.
  public static let decodeOnly: UInt32 = 128
}

/// A sequence's parameters: what a decoder found in the stream, and the
/// frame pool it asks for.
public struct SequenceInfo: Equatable, Sendable {
  public var width: Int
  public var height: Int
  public var format: FrameFormat
  /// The fewest frame buffers the decoder needs registered.
  public var buffers: Int
  /// The bytes each of them must hold.
  public var frameBytes: Int

  public init(width: Int, height: Int, format: FrameFormat, buffers: Int, frameBytes: Int) {
    self.width = width
    self.height = height
    self.format = format
    self.buffers = buffers
    self.frameBytes = frameBytes
  }
}
