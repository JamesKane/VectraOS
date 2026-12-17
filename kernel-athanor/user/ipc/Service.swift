// [BM] A service: one endpoint, a session per attached client (its Memory mapped here, named by a badge), and the loop that turns each
// call into a request for a generated server and answers it. A session ends with the kernel's BADGE_GONE notice (its Memory is unmapped).

import Sys

/// Sessions attached to the service in this program (one service per program), for tests and gauges.
nonisolated(unsafe) public var ipcLiveSessions = 0

public struct IPCService: ~Copyable {
  public let endpoint: Handle
  var bases: [UInt64] = []
  var sizes: [UInt64] = []

  public init(endpoint: consuming Handle) { self.endpoint = endpoint }

  /// How many sessions are attached.
  public var sessions: Int {
    var n = 0
    for s in sizes where s != 0 { n += 1 }
    return n
  }

  /// Serves calls until the endpoint ends, giving each request to `server`.
  public mutating func serve<S: IPCServing & ~Copyable>(_ server: inout S) throws(Status) {
    var m = Message()
    while true {
      let got: Received
      do { got = try Endpoint.receive(endpoint, into: &m) } catch {
        if error == .revoked || error == .badHandle { throw error }
        continue
      }
      if got.fromKernel {                                                     // BADGE_GONE: the session's last handle closed
        if got.tag == 1 { end(session: got.badge) }
        continue
      }
      switch got.tag {
      case 1: attach(&m, got.token)
      case IPCTag.inline, IPCTag.memory:
        guard let region = region(of: got.badge) else { refuse(got.token, IPCTag.noSession, &m); continue }
        guard let request = unpack(&m, tag: got.tag, region: region) else { refuse(got.token, IPCTag.malformed, &m); continue }
        do throws(IPCError<Never>) { try server.handle(request, token: got.token, region: region) } catch {}
      default:
        refuse(got.token, IPCTag.malformed, &m)
      }
    }
  }

  func region(of badge: UInt64) -> IPCRegion? {
    guard badge >= 1, Int(badge) <= bases.count, sizes[Int(badge) - 1] != 0 else { return nil }
    return IPCRegion(base: bases[Int(badge) - 1], size: sizes[Int(badge) - 1])
  }

  func refuse(_ token: consuming ReplyToken, _ tag: UInt64, _ m: inout Message) {
    for h in tailHandles(m) { close(raw: h) }
    m.count = 0; m.handleCount = 0
    try? Endpoint.reply(token, tag: tag, &m)
  }

  /// attach: words version, bytes, then the session Memory (a handle). Answers with the session's badge.
  mutating func attach(_ m: inout Message, _ token: consuming ReplyToken) {
    guard m.count == 3, m.handleCount == 1, m[0] == 1, m[1] >= 8192, m[1] <= 4 << 20, m[1] & 4095 == 0 else { refuse(token, IPCTag.malformed, &m); return }
    let memory = Handle(raw: m[2])
    var id = 0
    while id < sizes.count, sizes[id] != 0 { id += 1 }
    if id == sizes.count { bases.append(0); sizes.append(0) }
    guard let base = try? Memory.map(memory, length: m[1], Prot.read | Prot.write) else { refuse(token, IPCTag.noSession, &m); return }
    guard let badge = try? Endpoint.badge(endpoint, value: UInt64(id + 1)) else {
      try? Memory.unmap(base, length: m[1])
      refuse(token, IPCTag.noSession, &m)
      return
    }
    bases[id] = base; sizes[id] = m[1]
    ipcLiveSessions += 1
    m[0] = badge.raw; m.count = 1; m.handleCount = 1
    try? Endpoint.reply(token, tag: 0, &m)                                   // the client holds the badge; ours closes with `badge`
  }

  mutating func end(session badge: UInt64) {
    guard badge >= 1, Int(badge) <= bases.count, sizes[Int(badge) - 1] != 0 else { return }
    try? Memory.unmap(bases[Int(badge) - 1], length: sizes[Int(badge) - 1])
    bases[Int(badge) - 1] = 0; sizes[Int(badge) - 1] = 0
    ipcLiveSessions -= 1
  }

  /// The wire message a call carries: inline, or read from the session Memory.
  func unpack(_ m: inout Message, tag: UInt64, region: IPCRegion) -> IPCMessage? {
    let handles = tailHandles(m)
    if tag == IPCTag.inline {
      let n = Int(m[0])
      guard n <= (m.count - m.handleCount - 1) * 8 else { for h in handles { close(raw: h) }; return nil }
      return IPCMessage(bytes: getBytes(m, at: 1, count: n), handles: handles)
    }
    let offset = m[0] & 0xffff_ffff, length = m[0] >> 32
    guard offset < region.half, length <= region.half - offset else { for h in handles { close(raw: h) }; return nil }
    return IPCMessage(bytes: copyOut(from: region.base + offset, count: Int(length)), handles: handles)    // copied before it is decoded
  }
}
