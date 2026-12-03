// SPDX-License-Identifier: BSD-3-Clause

// The firmware's messages (linlon-vpu 03 section 3.5): the codes, the
// requests the boot handshake sends and how a response is read. Buffer
// descriptors and the options of a codec's session are the video class's.

public enum VPURequest {
  public static let go: UInt16 = 1001
  public static let stop: UInt16 = 1002
  public static let inputFlush: UInt16 = 1003
  public static let outputFlush: UInt16 = 1004
  public static let switchOut: UInt16 = 1005
  public static let ping: UInt16 = 1006
  public static let dump: UInt16 = 1008
  public static let job: UInt16 = 1009
  public static let setOption: UInt16 = 1010
  public static let idleAcknowledge: UInt16 = 1012
  public static let debug: UInt16 = 1013
}

public enum VPUResponse {
  public static let switchedIn: UInt16 = 2001
  public static let switchedOut: UInt16 = 2002
  public static let optionConfirmed: UInt16 = 2003
  public static let jobDequeued: UInt16 = 2004
  public static let input: UInt16 = 2005
  public static let output: UInt16 = 2006
  public static let pong: UInt16 = 2009
  public static let error: UInt16 = 2010
  public static let stateChange: UInt16 = 2011
  public static let idle: UInt16 = 2013
  public static let optionFailed: UInt16 = 2017
  public static let debug: UInt16 = 2019
}

public enum VPUOption {
  /// The firmware's own watchdog's timeout; 0 disables it (03 section 3.5.3).
  public static let watchdogTimeout: UInt32 = 42
}

public enum VPUMessages {
  static func word(_ v: UInt32) -> [UInt8] {
    [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 24)]
  }

  public static func debug(level: UInt32) -> VPUMessage { VPUMessage(code: VPURequest.debug, payload: word(level)) }
  public static func setOption(_ index: UInt32, _ argument: UInt32) -> VPUMessage {
    VPUMessage(code: VPURequest.setOption, payload: word(index) + word(argument))
  }
  /// `JOB` (03 section 3.5.2): the cores, the frames before the job ends (0 no limit) and the flags.
  public static func job(cores: Int, frames: Int, flags: UInt32 = 0) -> VPUMessage {
    VPUMessage(code: VPURequest.job, payload: [UInt8(cores & 0xFF), UInt8(cores >> 8 & 0xFF), UInt8(frames & 0xFF), UInt8(frames >> 8 & 0xFF)] + word(flags))
  }
  public static let go = VPUMessage(code: VPURequest.go)
  public static let ping = VPUMessage(code: VPURequest.ping)
  public static let idleAcknowledge = VPUMessage(code: VPURequest.idleAcknowledge)

  /// A message's text for the status: its name and what the handshake reads in it.
  public static func describe(_ m: VPUMessage) -> String {
    switch m.code {
    case VPUResponse.switchedIn: return "SWITCHED_IN core \(m.u32(0) ?? 0)"
    case VPUResponse.switchedOut: return "SWITCHED_OUT core \(m.u32(0) ?? 0) reason \(m.u32(4) ?? 0) \(m.u32(8) ?? 0)"
    case VPUResponse.stateChange: return "STATE_CHANGE \(m.u32(0) ?? 99)"
    case VPUResponse.pong: return "PONG"
    case VPUResponse.idle: return "IDLE"
    case VPUResponse.jobDequeued: return "JOB_DEQUEUED"
    case VPUResponse.optionConfirmed: return "SET_OPTION_CONFIRM"
    case VPUResponse.optionFailed: return "SET_OPTION_FAIL \(errorText(m))"
    case VPUResponse.error: return "ERROR \(m.u32(0) ?? 0) \(errorText(m))"
    case VPUResponse.debug: return "DEBUG"
    default: return "message \(m.code), \(m.payload.count) bytes"
    }
  }

  /// The text after the first u32 of an `ERROR` or `SET_OPTION_FAIL`.
  static func errorText(_ m: VPUMessage) -> String {
    var bytes: [UInt8] = []
    var i = 4
    while i < m.payload.count && m.payload[i] != 0 && bytes.count < 128 {
      bytes.append(m.payload[i] >= 0x20 && m.payload[i] < 0x7F ? m.payload[i] : 0x3F)
      i += 1
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}

/// The boot handshake as the host sees it (03 sections 3.2, 3.7 and 3.8.1): the messages queued before the first
/// switch-in, and what has come back. The session has booted when the firmware has started on a core, is running
/// (`GO`'s `STATE_CHANGE`) and has answered `PING`.
public struct VPUBoot: Equatable, Sendable {
  public var core: Int?
  public var running = false
  public var ponged = false
  public var errorText: String?
  public var idles = 0
  /// Whether the host must answer each `IDLE` (protocol 2.4 and up, 3.1 and up: 03 section 3.1.2).
  public let acknowledgesIdle: Bool
  public var seen: [String] = []

  public init(protocolMajor: Int, protocolMinor: Int) {
    acknowledgesIdle = (protocolMajor == 2 && protocolMinor >= 4) || (protocolMajor == 3 && protocolMinor >= 1) || protocolMajor > 3
  }

  /// The messages to queue before the session is first scheduled, in order (03 section 3.8.1 items 1, 2, 3, 5, 6; the
  /// decoder's options between them are a session's, not the boot's).
  public static func initialMessages(cores: Int, frames: Int, debugLevel: UInt32 = 5) -> [VPUMessage] {
    [
      VPUMessages.debug(level: debugLevel),
      VPUMessages.setOption(VPUOption.watchdogTimeout, 0),
      VPUMessages.job(cores: cores, frames: frames),
      VPUMessages.go,
      VPUMessages.ping,
    ]
  }

  public var booted: Bool { core != nil && running && ponged && errorText == nil }

  /// Takes a message; the reply to send, if the protocol needs one.
  public mutating func take(_ m: VPUMessage) -> VPUMessage? {
    if seen.count < 24 { seen.append(VPUMessages.describe(m)) }
    switch m.code {
    case VPUResponse.switchedIn: core = Int(m.u32(0) ?? 0)
    case VPUResponse.stateChange: if m.u32(0) == 2 { running = true }
    case VPUResponse.pong: ponged = true
    case VPUResponse.error: errorText = VPUMessages.errorText(m)
    case VPUResponse.idle:
      idles += 1
      if acknowledgesIdle { return VPUMessages.idleAcknowledge }
    default: break
    }
    return nil
  }
}
