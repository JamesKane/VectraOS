// SPDX-License-Identifier: BSD-3-Clause

// What sits behind a session (D207 point 6): a codec that turns the bitstream
// buffers a client submitted into frames, or frames into bitstream. The
// class's files, rings and pools are the same over any of them, so a player
// has one path:
//
//   TestCodecEngine  the software codec the class's tests drive, `vxrle`
//   FirmwareEngine   a codec of the Sky1's video engine, which the engine's
//                    host starts a session of once the firmware's decode and
//                    encode are done; today it refuses to start
//
// An engine works on the client's buffers in place: it is given the region of
// the client's bitstream buffer and of its frame buffer, and writes into
// the output's. It never copies a buffer to another.

import Node

/// What `start` hands the engine: the session's configuration.
public struct EngineConfig: Sendable {
  public var codec: String
  public var direction: VideoDirection
  public var format: FrameFormat
  public var width: Int
  public var height: Int
  public var options: [EngineOption]

  public init(codec: String, direction: VideoDirection, format: FrameFormat, width: Int, height: Int,
              options: [EngineOption]) {
    self.codec = codec
    self.direction = direction
    self.format = format
    self.width = width
    self.height = height
    self.options = options
  }
}

public struct EngineOption: Equatable, Sendable {
  public var name: String
  public var value: String

  public init(name: String, value: String) {
    self.name = name
    self.value = value
  }
}

public enum EngineOpen {
  /// Started, holding this many bytes of the host's memory for the session
  /// (charged to its client's account).
  case ok(bytes: Int)
  /// Refused, and why (a line of the session's status).
  case refused(String)
}

/// What the first look at a bitstream buffer found.
public enum Probe {
  /// A picture of this sequence.
  case sequence(SequenceInfo)
  /// Parameter data only: no picture follows from this buffer.
  case config
  /// Not a bitstream this codec reads.
  case corrupt
}

public enum EngineFault: Error {
  case corrupt
  case tooSmall
}

/// A decoded frame: what its completion says.
public struct DecodedFrame {
  public var descriptor: FrameDescriptor
  public var length: Int
}

/// An encoded unit.
public struct EncodedUnit {
  public var length: Int
  public var keyFrame: Bool
}

open class SessionEngine {
  public init() {}

  /// Whether `name` is an option the codec takes, with `value`.
  open func accepts(option name: String, value: String) -> Bool { false }

  /// Starts the codec, once its session is configured.
  open func open(_ config: EngineConfig) -> EngineOpen { .refused("no codec") }

  /// The sequence a bitstream buffer belongs to.
  open func probe(_ bitstream: UnsafeRawBufferPointer) -> Probe { .corrupt }

  /// Decodes one picture into `frame`, whose size the session has checked
  /// against the sequence's.
  open func decode(_ bitstream: UnsafeRawBufferPointer, into frame: UnsafeMutableRawBufferPointer,
                   sequence: SequenceInfo) throws(EngineFault) -> DecodedFrame {
    throw .corrupt
  }

  /// Encodes one frame into `bitstream`.
  open func encode(_ frame: UnsafeRawBufferPointer, into bitstream: UnsafeMutableRawBufferPointer,
                   config: EngineConfig) throws(EngineFault) -> EncodedUnit {
    throw .corrupt
  }

  open func close() {}
}

// MARK: The test codec

/// `vxrle`, the class's software test codec: run-length coded luma, and
/// nothing like a standard. A picture is
///
///     "VXR1", width (u16 LE), height (u16 LE), then pairs of a run's
///     length (1 to 255) and its value, until width*height luma bytes
///
/// and a buffer that begins "VXRC" is parameter data. It decodes to NV12
/// with its chroma at 128, and encodes an NV12 frame's luma; every encoded
/// frame is a sync point. Its one option is `max-run`, the longest run an
/// encoder writes (1 to 255).
public final class TestCodecEngine: SessionEngine, @unchecked Sendable {
  public static let name = "vxrle"
  public static let maxSide = 4096
  /// The frame buffers a decoder asks for.
  public static let frameBuffers = 2

  var maxRun = 255

  public override init() { super.init() }

  public override func accepts(option name: String, value: String) -> Bool {
    guard VideoText.same(name, "max-run"), let n = VideoText.number(value), n >= 1, n <= 255 else { return false }
    return true
  }

  public override func open(_ config: EngineConfig) -> EngineOpen {
    guard config.format == .nv12 else { return .refused("vxrle takes nv12 frames only") }
    for o in config.options where VideoText.same(o.name, "max-run") { maxRun = VideoText.number(o.value) ?? 255 }
    if config.direction == .encode {
      guard config.width > 0, config.height > 0, config.width <= Self.maxSide, config.height <= Self.maxSide,
        config.width & 1 == 0, config.height & 1 == 0
      else { return .refused("an encoder needs an even size to \(Self.maxSide) on a side") }
    }
    // The host's state: the session's tables and a run list's worth.
    return .ok(bytes: 4096 + (config.direction == .encode ? 2 * config.width * config.height : 0))
  }

  static func header(_ b: UnsafeRawBufferPointer) -> (width: Int, height: Int)? {
    guard b.count >= 8, unsafe b[0] == 0x56, unsafe b[1] == 0x58, unsafe b[2] == 0x52, unsafe b[3] == 0x31 else { return nil }
    let w = Int(unsafe b[4]) | Int(unsafe b[5]) << 8, h = Int(unsafe b[6]) | Int(unsafe b[7]) << 8
    guard w > 0, h > 0, w <= maxSide, h <= maxSide, w & 1 == 0, h & 1 == 0 else { return nil }
    return (w, h)
  }

  public override func probe(_ b: UnsafeRawBufferPointer) -> Probe {
    if b.count >= 4, unsafe b[0] == 0x56, unsafe b[1] == 0x58, unsafe b[2] == 0x52, unsafe b[3] == 0x43 { return .config }
    guard let (w, h) = unsafe Self.header(b), let bytes = FrameFormat.nv12.frameBytes(width: w, height: h) else { return .corrupt }
    return .sequence(SequenceInfo(width: w, height: h, format: .nv12, buffers: Self.frameBuffers, frameBytes: bytes))
  }

  public override func decode(_ b: UnsafeRawBufferPointer, into frame: UnsafeMutableRawBufferPointer,
                              sequence: SequenceInfo) throws(EngineFault) -> DecodedFrame {
    guard let (w, h) = unsafe Self.header(b), w == sequence.width, h == sequence.height, frame.count >= sequence.frameBytes,
      let descriptor = FrameDescriptor.packed(.nv12, width: w, height: h)
    else { throw .corrupt }
    let luma = w * h
    var at = 8, out = 0
    while at + 1 < b.count, out < luma {
      let run = Int(unsafe b[at]), value = unsafe b[at + 1]
      guard run > 0, run <= luma - out else { throw .corrupt }
      for i in 0..<run { unsafe frame[out + i] = value }
      out += run
      at += 2
    }
    guard out == luma, at == b.count else { throw .corrupt }
    for i in luma..<sequence.frameBytes { unsafe frame[i] = 0x80 }
    return DecodedFrame(descriptor: descriptor, length: sequence.frameBytes)
  }

  public override func encode(_ frame: UnsafeRawBufferPointer, into out: UnsafeMutableRawBufferPointer,
                              config: EngineConfig) throws(EngineFault) -> EncodedUnit {
    let w = config.width, h = config.height, luma = w * h
    guard frame.count >= luma * 3 / 2 else { throw .corrupt }
    guard out.count >= 8 else { throw .tooSmall }
    unsafe out[0] = 0x56
    unsafe out[1] = 0x58
    unsafe out[2] = 0x52
    unsafe out[3] = 0x31
    unsafe out[4] = UInt8(w & 0xFF)
    unsafe out[5] = UInt8(w >> 8)
    unsafe out[6] = UInt8(h & 0xFF)
    unsafe out[7] = UInt8(h >> 8)
    var at = 8, i = 0
    while i < luma {
      let value = unsafe frame[i]
      var run = 1
      while i + run < luma, run < maxRun, unsafe frame[i + run] == value { run += 1 }
      guard at + 2 <= out.count else { throw .tooSmall }
      unsafe out[at] = UInt8(run)
      unsafe out[at + 1] = value
      at += 2
      i += run
    }
    return EncodedUnit(length: at, keyFrame: true)
  }
}

// MARK: The engine's firmware

/// A codec of the Sky1's video engine, as the session's host sees it: which
/// firmware image runs it, and where the host's side of it stands. The
/// engine's decode and encode paths are the next piece of the host; until
/// they are there a session of it is made, takes its options and its
/// ports, and is refused at `start`.
public final class FirmwareEngine: SessionEngine, @unchecked Sendable {
  /// The firmware image the codec runs (`h264dec`).
  public let image: String
  public let ready: Bool

  /// The options the firmware takes by name (the engine's `SET_OPTION`s).
  public static let options = ["nal-format", "frame-reorder", "rate-control", "gop", "qp"]

  public init(image: String, ready: Bool) {
    self.image = image
    self.ready = ready
    super.init()
  }

  public override func accepts(option name: String, value: String) -> Bool {
    guard VideoText.number(value) != nil || value.utf8.count > 0 else { return false }
    for o in Self.options where VideoText.same(o, name) { return true }
    return false
  }

  public override func open(_ config: EngineConfig) -> EngineOpen {
    ready
      ? .refused("\(image): the host doesn't run a codec on the engine yet")
      : .refused("the engine isn't up")
  }
}
