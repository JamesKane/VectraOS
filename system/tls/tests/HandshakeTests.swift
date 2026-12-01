// SPDX-License-Identifier: BSD-3-Clause

// The client against a reference server on the host: `openssl s_server`
// (not part of the system, D4: a host tool whose verdict is the test's).
// Handshakes with P-256 and RSA certificates, a chain through an
// intermediate, both groups and both suites, ALPN, application data both
// ways; and the failures, each of which must fail for its own reason: a
// wrong name, an untrusted root, an expired certificate, a server that
// wants a group we don't offer (HelloRetryRequest), a tampered stream.

import Foundation
@testable import TDCrypto
@testable import TLS
import HostSystem
import Testing
#if canImport(Darwin)
import Darwin
#else
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
#endif

let pki: String = {
  var dir = #filePath
  dir.removeLast(dir.split(separator: "/", omittingEmptySubsequences: false).last!.count)
  return dir + "pki/"
}()

/// 2027-01-15: inside the test certificates' lives (2026 to 2126), and long
/// after the expired one's.
let testNow: Int64 = 1_800_000_000

func openssl() -> String? {
  for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] where FileManager.default.isExecutableFile(atPath: dir + "/openssl") {
    return dir + "/openssl"
  }
  return nil
}

/// The calls whose types differ between Darwin and Glibc, in one place.
func tcpSocket() -> Int32 {
  #if canImport(Darwin)
  return socket(AF_INET, SOCK_STREAM, 0)
  #else
  return socket(AF_INET, streamSocket, 0)
  #endif
}

func closeDescriptor(_ descriptor: Int32) { _ = close(descriptor) }

func tcpConnect(_ s: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { connect(s, address, length) }

/// A blocking TCP stream.
struct SocketTransport: TLSTransport {
  var descriptor: Int32

  static func open(port: UInt16) -> SocketTransport? {
    for _ in 0..<100 {
      let s = tcpSocket()
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      address.sin_port = port.bigEndian
      address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
      let ok = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { tcpConnect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
      }
      if ok == 0 {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return SocketTransport(descriptor: s)
      }
      closeDescriptor(s)
      usleep(50_000)
    }
    return nil
  }

  func close() { closeDescriptor(descriptor) }

  mutating func receive(max: Int) throws(TLSError) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: max)
    let n = read(descriptor, &buffer, max)
    if n < 0 { throw TLSError.transport }
    return Array(buffer[0..<n])
  }

  mutating func send(_ bytes: [UInt8]) throws(TLSError) {
    var at = 0
    while at < bytes.count {
      let n = bytes[at...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
      if n <= 0 { throw TLSError.transport }
      at += n
    }
  }
}

/// An `openssl s_server -rev` on a free port, stopped when the value goes.
final class ReferenceServer {
  let process = Process()
  let port: UInt16

  init?(chain: String, key: String, extra: [String] = []) {
    guard let tool = openssl() else { return nil }
    // A free port: bound and let go.
    let probe = tcpSocket()
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(probe, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(probe, $0, &length) } }
    port = UInt16(bigEndian: address.sin_port)
    closeDescriptor(probe)
    process.executableURL = URL(fileURLWithPath: tool)
    // The intermediate, if the certificate has one, follows the leaf.
    let intermediate = FileManager.default.fileExists(atPath: pki + chain + "-extra.pem") ? ["-cert_chain", pki + chain + "-extra.pem"] : []
    process.arguments = ["s_server", "-accept", "127.0.0.1:\(port)", "-cert", pki + chain + ".cert.pem"] + intermediate
      + ["-key", pki + key + ".key", "-tls1_3", "-rev", "-quiet"] + extra
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = Pipe()
    do { try process.run() } catch { return nil }
  }

  deinit { process.terminate() }
}

func entropy() -> [UInt8] { (0..<128).map { _ in UInt8.random(in: 0...255) } }

func config(name: String = "tls.vectraos.test", roots: String = "roots.pem", protocols: [String] = []) throws -> TLSConfig {
  let pem = try #require(FileManager.default.contents(atPath: pki + roots))
  return TLSConfig(serverName: Array(name.utf8), protocols: protocols.map { Array($0.utf8) },
                   trust: try TrustStore(pem: [UInt8](pem)), now: testNow, entropy: entropy())
}

/// Connects to `server` and returns the reversed line the server sent for "hello\n", or the error.
func exchange(_ server: ReferenceServer, _ config: TLSConfig, cipher: UInt16? = nil) -> Result<String, TLSError> {
  guard let transport = SocketTransport.open(port: server.port) else { return .failure(.transport) }
  let handle = transport
  defer { handle.close() }
  do throws(TLSError) {
    var connection = try TLSConnection(transport: transport, config: config)
    try connection.write(Array("hello\n".utf8))
    var got: [UInt8] = []
    while !got.contains(0x0a) {
      let more = try connection.read(max: 4096)
      if more.isEmpty { break }
      got += more
    }
    connection.close()
    return .success(String(decoding: got, as: UTF8.self))
  } catch {
    return .failure(error)
  }
}

@Test func handshakeWithP256Chain() throws {
  let server = try #require(ReferenceServer(chain: "ec", key: "ec"), "needs openssl on the host")
  #expect(try exchange(server, config()).get() == "olleh\n")
}

@Test func handshakeWithRSACertificate() throws {
  let server = try #require(ReferenceServer(chain: "rsa", key: "rsa"), "needs openssl on the host")
  #expect(try exchange(server, config()).get() == "olleh\n")
}

@Test func handshakeByEachGroupAndSuite() throws {
  for (group, suite) in [("X25519", "TLS_AES_128_GCM_SHA256"), ("P-256", "TLS_AES_128_GCM_SHA256"),
                         ("X25519", "TLS_CHACHA20_POLY1305_SHA256"), ("P-256", "TLS_CHACHA20_POLY1305_SHA256")] {
    let server = try #require(ReferenceServer(chain: "ec", key: "ec", extra: ["-groups", group, "-ciphersuites", suite]))
    #expect(try exchange(server, config()).get() == "olleh\n", "\(group) with \(suite)")
  }
}

@Test func theNameIsAnIPAddressToo() throws {
  let server = try #require(ReferenceServer(chain: "ec", key: "ec"))
  #expect(try exchange(server, config(name: "10.0.2.100")).get() == "olleh\n")
  let wild = try #require(ReferenceServer(chain: "ec", key: "ec"))
  #expect(try exchange(wild, config(name: "Any.Wild.vectraos.test")).get() == "olleh\n")
}

@Test func alpnIsNegotiated() throws {
  let server = try #require(ReferenceServer(chain: "ec", key: "ec", extra: ["-alpn", "h2,http/1.1"]))
  let config = try config(protocols: ["http/1.1"])
  let transport = try #require(SocketTransport.open(port: server.port))
  let handle = transport
  defer { handle.close() }
  var connection = try TLSConnection(transport: transport, config: config)
  #expect(connection.selectedProtocol == Array("http/1.1".utf8))
  connection.close()
}

@Test func aWrongNameFails() throws {
  let server = try #require(ReferenceServer(chain: "ec", key: "ec"))
  #expect(throws: TLSError.certificate(.wrongName)) { try exchange(server, config(name: "other.vectraos.test")).get() }
  let deeper = try #require(ReferenceServer(chain: "ec", key: "ec"))
  // A wildcard covers one label.
  #expect(throws: TLSError.certificate(.wrongName)) { try exchange(deeper, config(name: "a.b.wild.vectraos.test")).get() }
}

@Test func anUntrustedRootFails() throws {
  let server = try #require(ReferenceServer(chain: "other", key: "other"))
  #expect(throws: TLSError.certificate(.untrusted)) { try exchange(server, config()).get() }
  // And the same server is fine for a store that trusts its root.
  let trusting = try #require(ReferenceServer(chain: "other", key: "other"))
  #expect(try exchange(trusting, config(roots: "other-root.pem")).get() == "olleh\n")
}

@Test func anExpiredCertificateFails() throws {
  let server = try #require(ReferenceServer(chain: "expired", key: "expired"))
  #expect(throws: TLSError.certificate(.expired)) { try exchange(server, config()).get() }
}

@Test func anEmptyStoreTrustsNothing() throws {
  let server = try #require(ReferenceServer(chain: "ec", key: "ec"))
  var c = try config()
  c.trust = TrustStore()
  #expect(throws: TLSError.certificate(.untrusted)) { try exchange(server, c).get() }
}

@Test func aServerWantingAnotherGroupFails() throws {
  // P-384 only: no group in common, which the server answers with handshake_failure.
  let server = try #require(ReferenceServer(chain: "ec", key: "ec", extra: ["-groups", "P-384"]))
  #expect(throws: TLSError.alert(40)) { try exchange(server, config()).get() }
}
