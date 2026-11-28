// SPDX-License-Identifier: BSD-3-Clause

// bin/tls-test: the TLS 1.3 client (D190) built as Embedded Swift and run
// on the target, against `openssl s_server` on the host (boot-tls). The
// guest dials 10.0.2.100's ports 4433 to 4435, which QEMU relays to three
// servers on the host (system/tls/tests/boot-tls.sh): a P-256 chain through
// an intermediate, an RSA-2048 certificate, and a chain from a root the
// image doesn't trust. Each server reverses the line it is sent. The roots
// the client trusts are /lib/tls/roots.pem, a PEM file of bootfs's, and the
// time is the system's UTC.
//
// Checks that must be able to fail do: a name the certificate doesn't
// cover fails with .wrongName, and the untrusted root with .untrusted, and
// the same server then succeeds once its root is trusted, so each failure
// is that cause alone.

import IPC
import Node
import Sys
import TDCrypto
import TLS

func text(_ s: StaticString) -> [UInt8] { unsafe Array(UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount)) }

struct Outcome {
  var reply: [UInt8]? = nil
  var error: TLSError? = nil
  var protocolName: [UInt8]? = nil
}

/// Dials `port` and runs a TLS exchange: "hello\n" sent, the reply read.
func exchange(_ ns: Namespace, port: StaticString, name: StaticString, trust: TrustStore, protocols: [[UInt8]] = []) -> Outcome {
  var out = Outcome()
  guard var tcp = try? ns.dial("tcp!10.0.2.100!" + String(decoding: text(port), as: UTF8.self)),
        let random = try? CPRNG.draw(count: 128) else {
    out.error = .transport
    return out
  }
  tcp.data.connection.timeout = 30_000_000_000
  let config = TLSConfig(serverName: text(name), protocols: protocols, trust: trust,
                         now: Clock.realtime() / 1_000_000_000, entropy: random)
  do throws(TLSError) {
    var tls = try TLSConnection(transport: NetTransport(tcp), config: config)
    out.protocolName = tls.selectedProtocol
    try tls.write(text("hello\n"))
    var got: [UInt8] = []
    while !got.contains(0x0a) {
      let more = try tls.read(max: 4096)
      if more.isEmpty { break }
      got += more
    }
    tls.close()
    out.reply = got
  } catch {
    out.error = error
  }
  return out
}

@main struct TLSTest {
  static func main() {
    guard let ns = try? Namespace(Startup.current) else {
      check(false, "a namespace")
      Process.exit(code: 1)
    }
    // The stack needs its DHCP lease before a dial.
    let leased = within(30) { !(ns.readText("/net/ndb") ?? "").isEmpty }
    check(leased, "the network has its lease")

    var pem: [UInt8] = []
    if var f = try? ns.open("/lib/tls/roots.pem"), let bytes = try? f.readAll() { pem = bytes }
    check(!pem.isEmpty, "/lib/tls/roots.pem is in the image")
    let store = (try? TrustStore(pem: pem)) ?? TrustStore()
    check(store.count == 2, "the root store has the test's two roots")

    // A P-256 chain through an intermediate.
    var r = exchange(ns, port: "4433", name: "tls.vectraos.test", trust: store, protocols: [text("http/1.1")])
    check(r.error == nil && r.reply.map { Array($0) == text("olleh\n") } == true, "a P-256 chain through an intermediate, data both ways")
    check(r.protocolName == nil, "no ALPN from a server that has none")

    // An RSA-2048 certificate (PKCS#1 v1.5 issuer signature, PSS handshake signature).
    r = exchange(ns, port: "4434", name: "tls.vectraos.test", trust: store)
    check(r.error == nil && r.reply.map { Array($0) == text("olleh\n") } == true, "an RSA-2048 certificate")

    // The server's address as the name, which its certificate covers.
    r = exchange(ns, port: "4433", name: "10.0.2.100", trust: store)
    check(r.error == nil && r.reply != nil, "the server's IP address as its name")

    // A name the certificate doesn't cover.
    r = exchange(ns, port: "4433", name: "other.vectraos.test", trust: store)
    check(r.error == .certificate(.wrongName) && r.reply == nil, "a wrong name fails")

    // A root nothing trusts, then the same server once it is trusted.
    r = exchange(ns, port: "4435", name: "tls.vectraos.test", trust: store)
    check(r.error == .certificate(.untrusted) && r.reply == nil, "an untrusted root fails")
    r = exchange(ns, port: "4435", name: "tls.vectraos.test", trust: TrustStore())
    check(r.error == .certificate(.untrusted), "an empty store trusts nothing")
    var more = store
    var other: [UInt8] = []
    if var f = try? ns.open("/lib/tls/other-root.pem"), let bytes = try? f.readAll() { other = bytes }
    if let combined = try? TrustStore(pem: pem + other), combined.count == 3 { more = combined }
    r = exchange(ns, port: "4435", name: "tls.vectraos.test", trust: more)
    check(r.error == nil && r.reply != nil, "the same server, its root trusted")

    print("tls-test: \(failures == 0 ? "passed" : "FAILED")")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
