// SPDX-License-Identifier: BSD-3-Clause

// The ABI's values as Sys's types: statuses, rights, call numbers and the
// support page. The header is the one source (athanor/abi.h, module
// AthanorAbi, re-exported, so Sys's users name the rest of the ABI the same
// way), except Status's cases, which an enum needs as literals, and the
// operations of the multiplexed calls and vm_map's protection bits, which
// the header gives in its comments.

@_exported import AthanorAbi

/// A call's status (abi.h `ath_status`), as the error a Sys call throws. 0
/// is Ok and is never thrown.
public enum Status: UInt32, Error, Equatable, Sendable {
  case ok = 0x00, badHandle = 0x01, noRights = 0x02, invalid = 0x03, wouldBlock = 0x04, noMemory = 0x05, unsupported = 0x06
  case budgetExceeded = 0x07, busy = 0x0a, revoked = 0x0e, timedOut = 0x15, canceled = 0x17, stale = 0x18, poisoned = 0x19, limit = 0x1a
  /// A status the header does not name (a newer kernel): kept as itself.
  case other = 0xffff_ffff

  /// What a server that can take no more of something answers, as the hosted Sys names it.
  public static var noResources: Status { .limit }

  /// A call's status register as a Status.
  @inline(__always) public init(raw: UInt64) { self = Status(rawValue: UInt32(truncatingIfNeeded: raw)) ?? .other }
}

/// What a handle allows (abi.h `ath_rights`): bits 0 to 7 every kind's,
/// the rest the kind's own, so two kinds' rights may share a bit. A handle
/// keeps its rights when it travels in a message; GRANT lets it travel.
public struct Rights: Equatable, Sendable {
  public var bits: UInt64
  public init(_ bits: UInt64) { self.bits = bits }
  static func of(_ r: ath_rights) -> Rights { Rights(UInt64(r.rawValue)) }

  public static var grant: Rights { of(ATH_RIGHT_GRANT) }
  public static var destroy: Rights { of(ATH_RIGHT_DESTROY) }
  public static var inspect: Rights { of(ATH_RIGHT_INSPECT) }
  public static var debug: Rights { of(ATH_RIGHT_DEBUG) }
  public static var manage: Rights { of(ATH_RIGHT_MANAGE) }
  /// Memory and Window: what a mapping of it may allow, and RESIZE.
  public static var mapRead: Rights { of(ATH_RIGHT_MAP_READ) }
  public static var mapWrite: Rights { of(ATH_RIGHT_MAP_WRITE) }
  public static var mapExec: Rights { of(ATH_RIGHT_MAP_EXEC) }
  public static var resize: Rights { of(ATH_RIGHT_RESIZE) }
  /// Scheduling context: BIND; Thread: START; Trap: INVOKE.
  public static var bind: Rights { of(ATH_RIGHT_BIND) }
  public static var start: Rights { of(ATH_RIGHT_START) }
  public static var invoke: Rights { of(ATH_RIGHT_INVOKE) }
  /// Endpoint: CALL (a client's, and a Badge's) and REPLY (the server's).
  public static var call: Rights { of(ATH_RIGHT_CALL) }
  public static var reply: Rights { of(ATH_RIGHT_REPLY) }
  /// Signal: RAISE and WAIT (WAIT also a Wait_Set's, and a Line's).
  public static var raise: Rights { of(ATH_RIGHT_RAISE) }
  public static var wait: Rights { of(ATH_RIGHT_WAIT) }
  /// Domain: KILL.
  public static var kill: Rights { of(ATH_RIGHT_KILL) }
  /// Doorbell: RING.
  public static var ring: Rights { of(ATH_RIGHT_RING) }

  public static func | (a: Rights, b: Rights) -> Rights { Rights(a.bits | b.bits) }
}

/// The call numbers (abi.h `ath_call`).
public enum Call {
  static func of(_ c: ath_call) -> UInt64 { UInt64(c.rawValue) }
  public static var capClose: UInt64 { of(ATH_CALL_CAP_CLOSE) }
  public static var capAttenuate: UInt64 { of(ATH_CALL_CAP_ATTENUATE) }
  public static var capCopy: UInt64 { of(ATH_CALL_CAP_COPY) }
  public static var capInfo: UInt64 { of(ATH_CALL_CAP_INFO) }
  public static var memCreate: UInt64 { of(ATH_CALL_MEM_CREATE) }
  public static var vmMap: UInt64 { of(ATH_CALL_VM_MAP) }
  public static var vmUnmap: UInt64 { of(ATH_CALL_VM_UNMAP) }
  public static var vmProtect: UInt64 { of(ATH_CALL_VM_PROTECT) }
  public static var schedCreate: UInt64 { of(ATH_CALL_SCHED_CREATE) }
  public static var threadCreate: UInt64 { of(ATH_CALL_THREAD_CREATE) }
  public static var threadStart: UInt64 { of(ATH_CALL_THREAD_START) }
  public static var threadExit: UInt64 { of(ATH_CALL_THREAD_EXIT) }
  public static var threadInfo: UInt64 { of(ATH_CALL_THREAD_INFO) }
  public static var addrWait: UInt64 { of(ATH_CALL_ADDR_WAIT) }
  public static var addrWake: UInt64 { of(ATH_CALL_ADDR_WAKE) }
  public static var ipcCall: UInt64 { of(ATH_CALL_IPC_CALL) }
  public static var ipcRecv: UInt64 { of(ATH_CALL_IPC_RECV) }
  public static var ipcReply: UInt64 { of(ATH_CALL_IPC_REPLY) }
  public static var ipcReplyRecv: UInt64 { of(ATH_CALL_IPC_REPLY_RECV) }
  public static var endpointCreate: UInt64 { of(ATH_CALL_ENDPOINT_CREATE) }
  public static var badgeMint: UInt64 { of(ATH_CALL_BADGE_MINT) }
  public static var signalCreate: UInt64 { of(ATH_CALL_SIGNAL_CREATE) }
  public static var signalRaise: UInt64 { of(ATH_CALL_SIGNAL_RAISE) }
  public static var signalWait: UInt64 { of(ATH_CALL_SIGNAL_WAIT) }
  public static var waitsetCreate: UInt64 { of(ATH_CALL_WAITSET_CREATE) }
  public static var waitsetWatch: UInt64 { of(ATH_CALL_WAITSET_WATCH) }
  public static var waitsetWait: UInt64 { of(ATH_CALL_WAITSET_WAIT) }
  public static var domainCreate: UInt64 { of(ATH_CALL_DOMAIN_CREATE) }
  public static var domainKill: UInt64 { of(ATH_CALL_DOMAIN_KILL) }
  public static var faultBind: UInt64 { of(ATH_CALL_FAULT_BIND) }
  public static var domainInfo: UInt64 { of(ATH_CALL_DOMAIN_INFO) }
  public static var logWrite: UInt64 { of(ATH_CALL_LOG_WRITE) }
  public static var lease: UInt64 { of(ATH_CALL_LEASE) }
  public static var mem: UInt64 { of(ATH_CALL_MEM) }
  public static var debug: UInt64 { of(ATH_CALL_DEBUG) }
  public static var sched: UInt64 { of(ATH_CALL_SCHED) }
  public static var random: UInt64 { of(ATH_CALL_RANDOM) }
  public static var doorbell: UInt64 { of(ATH_CALL_DOORBELL) }
}

/// The object kinds (abi.h `ath_kind`), as `cap_info` reports them.
public enum Kind {
  static func of(_ k: ath_kind) -> UInt64 { UInt64(k.rawValue) }
  public static var domain: UInt64 { of(ATH_KIND_DOMAIN) }
  public static var thread: UInt64 { of(ATH_KIND_THREAD) }
  public static var schedContext: UInt64 { of(ATH_KIND_SCHED_CONTEXT) }
  public static var memory: UInt64 { of(ATH_KIND_MEMORY) }
  public static var endpoint: UInt64 { of(ATH_KIND_ENDPOINT) }
  public static var signal: UInt64 { of(ATH_KIND_SIGNAL) }
  public static var waitSet: UInt64 { of(ATH_KIND_WAIT_SET) }
  public static var doorbell: UInt64 { of(ATH_KIND_DOORBELL) }
  public static var window: UInt64 { of(ATH_KIND_WINDOW) }
  public static var line: UInt64 { of(ATH_KIND_LINE) }
  public static var stream: UInt64 { of(ATH_KIND_STREAM) }
  public static var lease: UInt64 { of(ATH_KIND_LEASE) }
  public static var replyToken: UInt64 { of(ATH_KIND_REPLY_TOKEN) }
  public static var badge: UInt64 { of(ATH_KIND_BADGE) }
}

/// lease's operations (call 33), as the header numbers them.
public enum LeaseOp {
  public static let root: UInt64 = 0, window: UInt64 = 1, line: UInt64 = 2, ack: UInt64 = 3, info: UInt64 = 4, stream: UInt64 = 5
  public static let attach: UInt64 = 6, detach: UInt64 = 7, platform: UInt64 = 8, state: UInt64 = 11, message: UInt64 = 14
  public static let destroy: UInt64 = 15, steer: UInt64 = 16, derive: UInt64 = 17, ports: UInt64 = 18, notify: UInt64 = 19
  public static let reach: UInt64 = 20
}

/// doorbell's operations (call 38): CREATE(signal, ring bits, gone bits), RING(doorbell).
public enum DoorbellOp { public static let create: UInt64 = 0, ring: UInt64 = 1 }

/// sched's operations (call 36): CONFIGURE(sched, w1, w2), INFO(sched) ->
/// w1, w2, remaining, throttles, BIND(thread, sched), YIELD(). w1 = kind |
/// priority << 8 | quantum << 32, w2 = budget | period << 32.
public enum SchedOp { public static let configure: UInt64 = 0, info: UInt64 = 1, bind: UInt64 = 2, yield: UInt64 = 3 }

/// vm_map's and vm_protect's protection bits.
public enum Prot { public static let read: UInt64 = 1, write: UInt64 = 2, exec: UInt64 = 4 }

/// The support page (abi.h): the ABI version, the cores, the counter's
/// rate, the firmware's UTC reading and the load words, read with no call.
public var supportPage: UInt64 { ATH_SUPPORT_ADDRESS }
