// SPDX-License-Identifier: BSD-3-Clause

// RFC 8448 section 3, the simple 1-RTT handshake: the client is fed the
// trace's ClientHello and ephemeral key, then the server's records as the
// RFC prints them. It must derive the RFC's traffic secrets, verify the
// server's RSA-PSS CertificateVerify and Finished, send the RFC's client
// Finished record byte for byte, and then carry the RFC's application
// records both ways. The trace's certificate is a self-signed 1024-bit
// RSA one with no subject alternative name, so the chain check is off here
// (`checksChain`); the chain check has its own tests.

@testable import TDCrypto
@testable import TLS
import Testing

func unhex(_ s: String) -> [UInt8] {
  var out: [UInt8] = []
  var high: UInt8? = nil
  for c in s.utf8 {
    let v: UInt8
    switch c {
    case 0x30...0x39: v = c - 0x30
    case 0x61...0x66: v = c - 0x61 + 10
    case 0x41...0x46: v = c - 0x41 + 10
    default: continue
    }
    if let h = high {
      out.append(h << 4 | v)
      high = nil
    } else {
      high = v
    }
  }
  return out
}

func hex(_ b: [UInt8]) -> String {
  let digits = Array("0123456789abcdef")
  return String(b.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] })
}

/// A client set up as the trace's.
func traceClient() -> TLSClient {
  var entropy = [UInt8](repeating: 0x11, count: 128)
  entropy.replaceSubrange(64..<96, with: unhex(RFC8448.clientPrivateKey))
  var client = TLSClient(config: TLSConfig(serverName: Array("server".utf8), trust: TrustStore(), now: 1_700_000_000, entropy: entropy))
  client.tracing = true
  client.checksChain = false
  client.fixedHello = unhex(RFC8448.clientHello)
  return client
}

@Test func rfc8448Handshake() throws {
  var client = traceClient()
  #expect(client.hello() == [0x16, 0x03, 0x01, 0x00, 0xc4] + unhex(RFC8448.clientHello))

  // The ServerHello: x25519 against the trace's server key.
  var out = try client.receive(unhex(RFC8448.serverHelloRecord))
  #expect(out.send.isEmpty)
  #expect(client.trace.contains { $0.0 == "s hs traffic" && $0.1 == unhex(RFC8448.serverHandshakeTraffic) })
  #expect(client.trace.contains { $0.0 == "c hs traffic" && $0.1 == unhex(RFC8448.clientHandshakeTraffic) })

  // EncryptedExtensions, Certificate, CertificateVerify, Finished: one record.
  out = try client.receive(unhex(RFC8448.serverFlight))
  #expect(out.send == unhex(RFC8448.clientFinishedRecord))
  #expect(client.isEstablished)
  #expect(client.cipherSuite == 0x1301)
  #expect(client.trace.contains { $0.0 == "c ap traffic" && $0.1 == unhex(RFC8448.clientApplicationTraffic) })
  #expect(client.trace.contains { $0.0 == "s ap traffic" && $0.1 == unhex(RFC8448.serverApplicationTraffic) })

  // The server's NewSessionTicket is accepted and dropped.
  out = try client.receive(unhex(RFC8448.ticketRecord))
  #expect(out.send.isEmpty && out.application.isEmpty)

  // Application data both ways: 50 bytes, 0, 1, 2, ...
  let payload = (0..<50).map { UInt8($0) }
  #expect(try client.seal(payload) == unhex(RFC8448.clientApplicationRecord))
  out = try client.receive(unhex(RFC8448.serverApplicationRecord))
  #expect(out.application == payload)
}

@Test func rfc8448RefusesChangedRecords() throws {
  // A flipped bit in any byte of the server's encrypted flight fails its tag.
  let flight = unhex(RFC8448.serverFlight)
  for index in [5, 100, 400, flight.count - 1] {
    var client = traceClient()
    _ = client.hello()
    _ = try client.receive(unhex(RFC8448.serverHelloRecord))
    var bad = flight
    bad[index] ^= 0x01
    #expect(throws: TLSError.badRecordMAC) { _ = try client.receive(bad) }
  }
  // The same record in pieces is the same record.
  var client = traceClient()
  _ = client.hello()
  _ = try client.receive(unhex(RFC8448.serverHelloRecord))
  var sent: [UInt8] = []
  for piece in stride(from: 0, to: flight.count, by: 37) {
    sent += try client.receive(Array(flight[piece..<min(piece + 37, flight.count)])).send
  }
  #expect(sent == unhex(RFC8448.clientFinishedRecord))
  // A record from the future (the wrong sequence number) fails too.
  var late = traceClient()
  _ = late.hello()
  _ = try late.receive(unhex(RFC8448.serverHelloRecord))
  #expect(throws: TLSError.badRecordMAC) { _ = try late.receive(unhex(RFC8448.ticketRecord)) }
}

@Test func rfc8448ServerHelloIsChecked() throws {
  // A server that picks TLS 1.2: supported_versions absent.
  var hello = unhex(RFC8448.serverHelloRecord)
  // Change the supported_versions extension's type (00 2b) to another unknown one: refused.
  let tail = hello.count - 6
  hello[tail + 1] = 0x2c
  var client = traceClient()
  _ = client.hello()
  #expect(throws: TLSError.illegalParameter) { _ = try client.receive(hello) }
  // A suite we didn't offer.
  var other = unhex(RFC8448.serverHelloRecord)
  other[5 + 4 + 2 + 32 + 1 + 1] = 0x02
  client = traceClient()
  _ = client.hello()
  #expect(throws: TLSError.illegalParameter) { _ = try client.receive(other) }
  // An alert from the server is the server's.
  client = traceClient()
  _ = client.hello()
  #expect(throws: TLSError.alert(40)) { _ = try client.receive([21, 3, 3, 0, 2, 2, 40]) }
}

@Test func rfc8448NothingArrivesInTheClearAfterTheServerHello() throws {
  var client = traceClient()
  _ = client.hello()
  _ = try client.receive(unhex(RFC8448.serverHelloRecord))
  // A plaintext Finished, or alert, once the handshake is encrypted, is refused.
  #expect(throws: TLSError.unexpectedMessage) { _ = try client.receive([22, 3, 3, 0, 4, 20, 0, 0, 0]) }
  var other = traceClient()
  _ = other.hello()
  _ = try other.receive(unhex(RFC8448.serverHelloRecord))
  #expect(throws: TLSError.unexpectedMessage) { _ = try other.receive([21, 3, 3, 0, 2, 1, 0]) }
  // A change_cipher_spec is the compatibility record's, and ignored.
  var third = traceClient()
  _ = third.hello()
  _ = try third.receive(unhex(RFC8448.serverHelloRecord))
  #expect(try third.receive([20, 3, 3, 0, 1, 1]).send.isEmpty)
}
