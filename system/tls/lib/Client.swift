// SPDX-License-Identifier: BSD-3-Clause

// A TLS 1.3 client (RFC 8446), sans-IO: `hello()` gives the bytes to send
// first, `receive` takes what the server sent and gives what to send back
// and the application data it carried, `seal` protects application data.
// The profile is in tls(2). One full 1-RTT handshake with the server
// authenticated by a certificate chain; no 0-RTT, no resumption, no
// client certificates, no HelloRetryRequest. The client's ephemeral keys
// come from the entropy it is given, and are dropped with the handshake.

import TDCrypto

public enum TLSError: Error, Equatable {
  case decode  // a message that doesn't parse
  case unexpectedMessage
  case illegalParameter
  case unsupported  // TLS 1.2 or older, a HelloRetryRequest, a suite or group we didn't offer
  case badRecordMAC
  case recordOverflow
  case badSignature  // CertificateVerify, or Finished
  case certificate(CertificateError)
  case alert(UInt8)  // the server's fatal alert
  case closed  // the server's close_notify
  case notEstablished
  case transport  // the connection under it failed (TLSConnection's)

  /// The alert a client sends for it (RFC 8446 §6.2).
  var alertDescription: UInt8 {
    switch self {
    case .decode: return 50
    case .unexpectedMessage, .notEstablished: return 10
    case .illegalParameter: return 47
    case .unsupported: return 40
    case .badRecordMAC: return 20
    case .recordOverflow: return 22
    case .badSignature: return 51
    case .certificate(let c):
      switch c {
      case .expired, .notYetValid: return 45
      case .untrusted: return 48
      default: return 42
      }
    default: return 80
    }
  }
}

public struct TLSConfig {
  /// The name the certificate must cover: a host name or a dotted IPv4
  /// address, as bytes. It is sent as the server name unless it is an address.
  public var serverName: [UInt8]
  /// The application protocols offered, in preference order (ALPN).
  public var protocols: [[UInt8]]
  public var trust: TrustStore
  /// The time for the certificates' validity, Unix seconds.
  public var now: Int64
  /// At least 128 bytes from a CSPRNG: the client random, the session id
  /// and the two ephemeral private keys. A handshake takes fresh ones.
  public var entropy: [UInt8]

  public init(serverName: [UInt8], protocols: [[UInt8]] = [], trust: TrustStore, now: Int64, entropy: [UInt8]) {
    self.serverName = serverName
    self.protocols = protocols
    self.trust = trust
    self.now = now
    self.entropy = entropy
  }
}

public struct TLSOutput {
  /// Bytes to send to the server.
  public var send: [UInt8] = []
  /// Application data the server sent.
  public var application: [UInt8] = []
  /// The server sent close_notify.
  public var closed = false
}

public struct TLSClient {
  enum State {
    case start, serverHello, encryptedExtensions, certificateOrRequest, certificate, certificateVerify, finished
    case established, closed
  }

  var config: TLSConfig
  var state = State.start
  var inbox: [UInt8] = []
  var handshake: [UInt8] = []
  var transcript = SHA256()
  var sessionID: [UInt8] = []
  var x25519Key: [UInt8] = []
  var p256Key: [UInt8] = []
  var suite: UInt16 = 0
  var handshakeSecret: [UInt8] = []
  var serverHandshake: [UInt8] = []
  var clientHandshake: [UInt8] = []
  var reader: Protection? = nil
  var writer: Protection? = nil
  var chain: [[UInt8]] = []
  var leaf: Certificate? = nil
  var certificateHash: [UInt8] = []
  var clientCertificateRequested = false
  /// The application protocol the server chose, if it chose one.
  public private(set) var selectedProtocol: [UInt8]? = nil
  /// The suite and the server's certificate chain, for tests and status.
  public var cipherSuite: UInt16 { suite }
  public var isEstablished: Bool { state == .established }

  /// For tests: the secrets of the handshake as they are derived, and
  /// stand-ins for what a trace fixes.
  var trace: [(String, [UInt8])] = []
  var tracing = false
  var checksChain = true
  var fixedHello: [UInt8]? = nil

  public init(config: TLSConfig) { self.config = config }

  // MARK: ClientHello

  /// The ClientHello, as a record to send first.
  public mutating func hello() -> [UInt8] {
    let e = config.entropy
    precondition(e.count >= 128)
    sessionID = fixedHello == nil ? Array(e[32..<64]) : []  // a fixed hello is a trace's, which has none
    x25519Key = Array(e[64..<96])
    var p = Array(e[96..<128])
    if !P256.isValidPrivateKey(p) { p = SHA256.hash(e) }
    p256Key = p
    var body: [UInt8] = [3, 3] + e[0..<32]
    body.append(32)
    body += sessionID
    body += [0, 4, 0x13, 0x01, 0x13, 0x03]  // the two suites
    body += [1, 0]  // no compression
    var x: [UInt8] = []
    // server_name, unless the name is an address (RFC 6066 §3).
    if Certificate.ipv4(config.serverName) == nil {
      let n = config.serverName
      x += TLSClient.extensionBytes(0, TLSClient.u16(n.count + 3) + [0] + TLSClient.u16(n.count) + n)
    }
    x += TLSClient.extensionBytes(10, TLSClient.u16(4) + [0x00, 0x1d, 0x00, 0x17])  // x25519, secp256r1
    // CertificateVerify's: ecdsa_secp256r1_sha256, rsa_pss_rsae_sha256/384/512.
    let verify: [UInt8] = [0x04, 0x03, 0x08, 0x04, 0x08, 0x05, 0x08, 0x06]
    x += TLSClient.extensionBytes(13, TLSClient.u16(verify.count) + verify)
    // The certificates': those, and PKCS#1 v1.5 with SHA-256/384/512, ECDSA with SHA-384/512.
    let cert = verify + [0x04, 0x01, 0x05, 0x01, 0x06, 0x01, 0x05, 0x03, 0x06, 0x03]
    x += TLSClient.extensionBytes(50, TLSClient.u16(cert.count) + cert)
    if !config.protocols.isEmpty {
      var list: [UInt8] = []
      for p in config.protocols { list.append(UInt8(p.count)); list += p }
      x += TLSClient.extensionBytes(16, TLSClient.u16(list.count) + list)
    }
    x += TLSClient.extensionBytes(43, [2, 3, 4])  // TLS 1.3 only
    let share25519 = X25519.publicKey(x25519Key)
    let shareP256 = P256.publicKey(privateKey: p256Key) ?? []
    var shares: [UInt8] = [0x00, 0x1d] + TLSClient.u16(32) + share25519
    shares += [0x00, 0x17] + TLSClient.u16(shareP256.count) + shareP256
    x += TLSClient.extensionBytes(51, TLSClient.u16(shares.count) + shares)
    body += TLSClient.u16(x.count) + x
    let message = fixedHello ?? (TLSClient.handshakeHeader(1, body.count) + body)
    transcript.update(message)
    state = .serverHello
    return [22, 3, 1] + TLSClient.u16(message.count) + message
  }

  static func u16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
  static func extensionBytes(_ type: Int, _ body: [UInt8]) -> [UInt8] { u16(type) + u16(body.count) + body }
  static func handshakeHeader(_ type: UInt8, _ length: Int) -> [UInt8] {
    [type, UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)]
  }

  // MARK: Receiving

  /// Takes bytes from the server. On an error the connection is dead:
  /// call `fatalAlert` and send it, then close.
  public mutating func receive(_ bytes: [UInt8]) throws(TLSError) -> TLSOutput {
    var out = TLSOutput()
    inbox += bytes
    do {
      try process(&out)
    } catch {
      state = .closed
      throw error
    }
    return out
  }

  mutating func process(_ out: inout TLSOutput) throws(TLSError) {
    while state != .closed, inbox.count >= 5 {
      let length = Int(inbox[3]) << 8 | Int(inbox[4])
      guard length <= 16384 + 256 else { throw TLSError.recordOverflow }
      guard inbox.count >= 5 + length else { return }
      let header = Array(inbox[0..<5])
      let body = Array(inbox[5..<(5 + length)])
      inbox.removeFirst(5 + length)
      var type = header[0]
      var content = body
      if type == 23, reader != nil {
        guard let (t, c) = reader!.unprotect(header: header, body: body) else { throw TLSError.badRecordMAC }
        guard c.count <= 16384 else { throw TLSError.recordOverflow }
        type = t
        content = c
      } else {
        guard length <= 16384 else { throw TLSError.recordOverflow }
        if type == 23 { throw TLSError.unexpectedMessage }
        // Once the handshake is encrypted, nothing else may arrive in the clear (§5.1, §5.2).
        if reader != nil, type != 20 { throw TLSError.unexpectedMessage }
      }
      switch type {
      case 20:  // change_cipher_spec: middlebox compatibility, before the handshake ends
        guard content == [1], state != .established else { throw TLSError.unexpectedMessage }
      case 21:
        guard content.count == 2 else { throw TLSError.decode }
        if content[1] == 0 {
          state = .closed
          out.closed = true
          return
        }
        throw TLSError.alert(content[1])
      case 22:
        handshake += content
        try handshakeMessages(&out)
      case 23:
        guard state == .established else { throw TLSError.unexpectedMessage }
        out.application += content
      default: throw TLSError.unexpectedMessage
      }
    }
  }

  mutating func handshakeMessages(_ out: inout TLSOutput) throws(TLSError) {
    while handshake.count >= 4 {
      let length = Int(handshake[1]) << 16 | Int(handshake[2]) << 8 | Int(handshake[3])
      guard length <= 1 << 18 else { throw TLSError.recordOverflow }
      guard handshake.count >= 4 + length else { return }
      let message = Array(handshake[0..<(4 + length)])
      handshake.removeFirst(4 + length)
      try handle(message[0], Array(message[4...]), message, &out)
      // Keys change at ServerHello and at Finished: nothing may follow in the record.
      if state == .encryptedExtensions || state == .established, !handshake.isEmpty, message[0] == 2 || message[0] == 20 {
        throw TLSError.unexpectedMessage
      }
    }
  }

  mutating func note(_ name: String, _ value: [UInt8]) {
    if tracing { trace.append((name, value)) }
  }

  mutating func handle(_ type: UInt8, _ body: [UInt8], _ message: [UInt8], _ out: inout TLSOutput) throws(TLSError) {
    switch (state, type) {
    case (.serverHello, 2):
      try serverHello(body)
      transcript.update(message)
      try deriveHandshakeKeys()
    case (.encryptedExtensions, 8):
      try encryptedExtensions(body)
      transcript.update(message)
      state = .certificateOrRequest
    case (.certificateOrRequest, 13):
      // A client without a certificate answers with an empty one (§4.4.2).
      clientCertificateRequested = true
      transcript.update(message)
      state = .certificate
    case (.certificateOrRequest, 11), (.certificate, 11):
      try certificate(body)
      transcript.update(message)
      certificateHash = transcript.finalize()
      state = .certificateVerify
    case (.certificateVerify, 15):
      try certificateVerify(body)
      transcript.update(message)
      state = .finished
    case (.finished, 20):
      try serverFinished(body, message, &out)
    case (.established, 4):  // NewSessionTicket: no resumption, so nothing to keep
      break
    case (.established, 24):
      try keyUpdate(body, &out)
    default:
      throw TLSError.unexpectedMessage
    }
  }

  // MARK: ServerHello

  mutating func serverHello(_ b: [UInt8]) throws(TLSError) {
    var r = Reader(b)
    guard try r.u16() == 0x0303 else { throw TLSError.unsupported }
    let random = try r.bytes(32)
    if random == TLSClient.helloRetryRequest { throw TLSError.unsupported }
    guard try r.bytes(Int(try r.u8())) == sessionID else { throw TLSError.illegalParameter }
    suite = UInt16(try r.u16())
    guard suite == Suite.aes128gcm || suite == Suite.chacha20poly1305 else { throw TLSError.illegalParameter }
    guard try r.u8() == 0 else { throw TLSError.illegalParameter }
    var extensions = Reader(try r.bytes(Int(try r.u16())))
    guard r.atEnd else { throw TLSError.decode }
    var version = 0, group = 0
    var share: [UInt8] = []
    while !extensions.atEnd {
      let type = try extensions.u16()
      var e = Reader(try extensions.bytes(Int(try extensions.u16())))
      switch type {
      case 43:
        version = try e.u16()
        guard e.atEnd else { throw TLSError.decode }
      case 51:
        group = try e.u16()
        share = try e.bytes(Int(try e.u16()))
        guard e.atEnd else { throw TLSError.decode }
      default: throw TLSError.illegalParameter  // an extension we didn't offer
      }
    }
    guard version == 0x0304 else { throw TLSError.unsupported }  // a server that answers TLS 1.2
    let shared: [UInt8]?
    switch group {
    case 0x001d:
      guard share.count == 32 else { throw TLSError.illegalParameter }
      shared = X25519.sharedSecret(x25519Key, share)
    case 0x0017:
      shared = P256.ecdh(privateKey: p256Key, peerPublic: share)
    default: throw TLSError.illegalParameter
    }
    guard let secret = shared else { throw TLSError.illegalParameter }
    let early = HKDFSHA256.extract(salt: Schedule.zeros, ikm: Schedule.zeros)
    let derived = Schedule.derive(early, "derived", Schedule.emptyHash)
    handshakeSecret = HKDFSHA256.extract(salt: derived, ikm: secret)
    note("ecdhe", secret)
    x25519Key = []
    p256Key = []
  }

  static let helloRetryRequest: [UInt8] = [
    0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
    0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
  ]

  mutating func deriveHandshakeKeys() throws(TLSError) {
    let hash = transcript.finalize()
    clientHandshake = Schedule.derive(handshakeSecret, "c hs traffic", hash)
    serverHandshake = Schedule.derive(handshakeSecret, "s hs traffic", hash)
    note("c hs traffic", clientHandshake)
    note("s hs traffic", serverHandshake)
    reader = Protection(secret: serverHandshake, suite: suite)
    writer = Protection(secret: clientHandshake, suite: suite)
    state = .encryptedExtensions
  }

  // MARK: The server's flight

  mutating func encryptedExtensions(_ b: [UInt8]) throws(TLSError) {
    var r = Reader(b)
    var list = Reader(try r.bytes(Int(try r.u16())))
    guard r.atEnd else { throw TLSError.decode }
    while !list.atEnd {
      let type = try list.u16()
      var e = Reader(try list.bytes(Int(try list.u16())))
      if type == 16 {  // ALPN: one name, one we offered
        var names = Reader(try e.bytes(Int(try e.u16())))
        let name = try names.bytes(Int(try names.u8()))
        guard names.atEnd, e.atEnd, config.protocols.contains(name) else { throw TLSError.illegalParameter }
        selectedProtocol = name
      }
    }
  }

  mutating func certificate(_ b: [UInt8]) throws(TLSError) {
    var r = Reader(b)
    guard try r.u8() == 0 else { throw TLSError.illegalParameter }  // the request context is empty
    var list = Reader(try r.bytes(Int(try r.u24())))
    guard r.atEnd else { throw TLSError.decode }
    chain = []
    while !list.atEnd {
      chain.append(try list.bytes(Int(try list.u24())))
      _ = try list.bytes(Int(try list.u16()))  // entry extensions (OCSP, SCT): not used
    }
    if checksChain {
      do {
        leaf = try config.trust.validate(chain: chain, name: config.serverName, now: config.now)
      } catch {
        throw TLSError.certificate(error)
      }
    } else if let first = chain.first {
      do { leaf = try Certificate(der: first) } catch { throw TLSError.certificate(error) }
    }
  }

  mutating func certificateVerify(_ b: [UInt8]) throws(TLSError) {
    var r = Reader(b)
    let algorithm = try r.u16()
    let signature = try r.bytes(Int(try r.u16()))
    guard r.atEnd, let leaf else { throw TLSError.decode }
    var content = [UInt8](repeating: 0x20, count: 64)
    content += Array("TLS 1.3, server CertificateVerify".utf8) + [0] + certificateHash
    var good = false
    switch (algorithm, leaf.key) {
    case (0x0403, .p256(let point)):
      if let (rr, ss) = ecdsaSignature(signature) {
        good = ECDSAP256.verify(publicKey: point, digest: SHA256.hash(content), r: rr, s: ss)
      }
    case (0x0804, .rsa(let k)): good = k.verifyPSS(digest: SHA256.hash(content), hash: .sha256, signature: signature, saltLength: 32)
    case (0x0805, .rsa(let k)): good = k.verifyPSS(digest: SHA384.hash(content), hash: .sha384, signature: signature, saltLength: 48)
    case (0x0806, .rsa(let k)): good = k.verifyPSS(digest: SHA512.hash(content), hash: .sha512, signature: signature, saltLength: 64)
    case (0x0403, _), (0x0804, _), (0x0805, _), (0x0806, _): throw TLSError.illegalParameter  // a key of another kind
    default: throw TLSError.illegalParameter  // an algorithm we didn't offer
    }
    guard good else { throw TLSError.badSignature }
  }

  func finishedData(_ secret: [UInt8], _ hash: [UInt8]) -> [UInt8] {
    HMACSHA256.authenticate(hash, key: Schedule.expandLabel(secret, "finished", [], 32))
  }

  mutating func serverFinished(_ b: [UInt8], _ message: [UInt8], _ out: inout TLSOutput) throws(TLSError) {
    let expected = finishedData(serverHandshake, transcript.finalize())
    guard b.count == 32, constantTimeEqual(b, expected) else { throw TLSError.badSignature }
    transcript.update(message)
    let serverDone = transcript.finalize()
    // The application keys come from the transcript through the server's Finished.
    let derived = Schedule.derive(handshakeSecret, "derived", Schedule.emptyHash)
    let master = HKDFSHA256.extract(salt: derived, ikm: Schedule.zeros)
    let clientApplication = Schedule.derive(master, "c ap traffic", serverDone)
    let serverApplication = Schedule.derive(master, "s ap traffic", serverDone)
    note("c ap traffic", clientApplication)
    note("s ap traffic", serverApplication)
    // The client's flight, under its handshake keys.
    var flight: [UInt8] = []
    if clientCertificateRequested {
      let empty: [UInt8] = TLSClient.handshakeHeader(11, 4) + [0, 0, 0, 0]
      transcript.update(empty)
      flight += writer!.protect(type: 22, empty)
    }
    let finished = TLSClient.handshakeHeader(20, 32) + finishedData(clientHandshake, transcript.finalize())
    note("client finished", finished)
    flight += writer!.protect(type: 22, finished)
    out.send += flight
    reader = Protection(secret: serverApplication, suite: suite)
    writer = Protection(secret: clientApplication, suite: suite)
    handshakeSecret = []
    serverHandshake = []
    clientHandshake = []
    chain = []
    state = .established
  }

  mutating func keyUpdate(_ b: [UInt8], _ out: inout TLSOutput) throws(TLSError) {
    guard b.count == 1, b[0] <= 1 else { throw TLSError.illegalParameter }
    reader = reader!.next()
    if b[0] == 1 {  // the server wants ours changed too: say so under the old keys
      out.send += writer!.protect(type: 22, TLSClient.handshakeHeader(24, 1) + [0])
      writer = writer!.next()
    }
  }

  // MARK: Sending

  /// Application data as records.
  public mutating func seal(_ data: [UInt8]) throws(TLSError) -> [UInt8] {
    guard state == .established else { throw TLSError.notEstablished }
    var out: [UInt8] = []
    var at = 0
    while at < data.count {
      let n = min(16384, data.count - at)
      out += writer!.protect(type: 23, Array(data[at..<(at + n)]))
      at += n
    }
    return out
  }

  /// close_notify, as a record (§6.1); the client sends no more.
  public mutating func closeNotify() -> [UInt8] {
    guard state == .established else { return [] }
    state = .closed
    return writer!.protect(type: 21, [1, 0])
  }

  /// A fatal alert for `error`, as the record to send before closing.
  public mutating func fatalAlert(_ error: TLSError) -> [UInt8] {
    let content: [UInt8] = [2, error.alertDescription]
    if writer != nil { return writer!.protect(type: 21, content) }
    return [21, 3, 3, 0, 2] + content
  }
}

/// A big-endian cursor over a message.
struct Reader {
  let bytes: [UInt8]
  var at = 0
  init(_ bytes: [UInt8]) { self.bytes = bytes }
  var atEnd: Bool { at == bytes.count }

  mutating func u8() throws(TLSError) -> UInt8 {
    guard at < bytes.count else { throw TLSError.decode }
    at += 1
    return bytes[at - 1]
  }
  mutating func u16() throws(TLSError) -> Int { Int(try u8()) << 8 | Int(try u8()) }
  mutating func u24() throws(TLSError) -> Int { Int(try u8()) << 16 | Int(try u8()) << 8 | Int(try u8()) }
  mutating func bytes(_ n: Int) throws(TLSError) -> [UInt8] {
    guard n <= bytes.count - at else { throw TLSError.decode }
    at += n
    return Array(bytes[(at - n)..<at])
  }
}
