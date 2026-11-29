// SPDX-License-Identifier: BSD-3-Clause

// Certificates and the chain check, against the committed test PKI
// (pki/make.sh): the good chains, and each way a chain is wrong, which must
// fail with its own error and no other. Names, times, DER and PEM.

import Foundation
@testable import TDCrypto
@testable import TLS
import Testing

func pem(_ name: String) throws -> [UInt8] {
  [UInt8](try #require(FileManager.default.contents(atPath: pki + name)))
}

/// The first certificate of a PEM file, as DER.
func der(_ name: String) throws -> [UInt8] {
  try #require(PEM.certificates(try pem(name))?.first)
}

func store() throws -> TrustStore { try TrustStore(pem: try pem("roots.pem")) }
func name(_ s: String) -> [UInt8] { Array(s.utf8) }

@Test func goodChainsValidate() throws {
  let roots = try store()
  #expect(roots.count == 2)
  let leaf = try roots.validate(chain: [try der("ec.cert.pem"), try der("ec-ca.pem")], name: name("tls.vectraos.test"), now: testNow)
  #expect(leaf.dnsNames.count == 2)
  // A chain may end in the root itself, and a leaf may come straight from a root.
  _ = try roots.validate(chain: [try der("rsa.cert.pem")], name: name("tls.vectraos.test"), now: testNow)
  _ = try roots.validate(chain: [try der("rsa.cert.pem"), try der("root-rsa.pem")], name: name("tls.vectraos.test"), now: testNow)
}

@Test func eachWrongChainFailsForItsOwnReason() throws {
  let roots = try store()
  func verdict(_ chain: [[UInt8]], _ host: String = "tls.vectraos.test", at now: Int64 = testNow) -> CertificateError? {
    do { _ = try roots.validate(chain: chain, name: name(host), now: now) } catch { return error }
    return nil
  }
  let ec = try der("ec.cert.pem"), ca = try der("ec-ca.pem")
  #expect(verdict([ec, ca]) == nil)
  // The intermediate is missing: nothing in the store issued the leaf.
  #expect(verdict([ec]) == .untrusted)
  // Out of order.
  #expect(verdict([ca, ec]) == .untrusted)
  // A root nothing trusts.
  #expect(verdict([try der("other.cert.pem")]) == .untrusted)
  // Not for this name.
  #expect(verdict([ec, ca], "tls.vectraos.test.example") == .wrongName)
  #expect(verdict([ec, ca], "") == .wrongName)
  // A changed signature, and a changed name under the same signature.
  var badSignature = ec
  badSignature[badSignature.count - 1] ^= 1
  #expect(verdict([badSignature, ca]) == .badSignature)
  var badName = ec
  let at = try #require(PEM.find(name("tls"), in: badName, from: 0))
  badName[at + 2] = UInt8(ascii: "t")
  #expect(verdict([badName, ca]) == .badSignature)
  // An issuer that is no CA, and one past its path length.
  #expect(verdict([try der("victim.cert.pem"), try der("badca.pem")]) == .notCA)
  #expect(verdict([try der("deep.cert.pem"), try der("ec-ca2.pem"), ca]) == .notCA)
  // Time: expired at the time of the test; in January 2020 its own dates hold, but the root's (2025 on) don't; before it, not yet valid.
  let expired = try der("expired.cert.pem")
  #expect(verdict([expired]) == .expired)
  #expect(verdict([expired], at: 1_578_700_000) == .untrusted)
  #expect(verdict([expired], at: 1_500_000_000) == .notYetValid)
  // Nothing at all, and too long a chain.
  #expect(verdict([]) == .malformed)
  #expect(verdict([[UInt8]](repeating: ec, count: 9)) == .tooDeep)
  #expect(verdict([[0x30, 0x03, 0x02, 0x01, 0x00]]) == .malformed)
}

@Test func namesAreMatchedAsRFC6125Says() throws {
  let c = try Certificate(der: try der("ec.cert.pem"))
  for yes in ["tls.vectraos.test", "TLS.Vectraos.TEST", "x.wild.vectraos.test", "10.0.2.100"] { #expect(c.covers(name(yes)), "\(yes)") }
  for no in ["", ".", "wild.vectraos.test", "a.b.wild.vectraos.test", ".wild.vectraos.test", "tls.vectraos.test.", "10.0.2.101",
             "10.0.2", "10.0.2.100.1", "vectraos.test", "ls.vectraos.test", "1.2.3.4"] {
    #expect(!c.covers(name(no)), "\(no)")
  }
  // The subject's common name isn't a name: this certificate's CN is its own.
  #expect(!c.covers(name("VectraOS test intermediate (P-256)")))
}

@Test func timesAreUnixSeconds() throws {
  func seconds(_ tag: UInt8, _ text: String) throws -> Int64 {
    let bytes = Array(text.utf8)
    return try Certificate.time(bytes, DERElement(tag: tag, header: 0, start: 0, end: bytes.count))
  }
  #expect(try seconds(0x18, "20260101000000Z") == 1_767_225_600)
  #expect(try seconds(0x17, "700101000000Z") == 0)
  #expect(try seconds(0x17, "491231235959Z") == 2_524_607_999)
  #expect(try seconds(0x17, "500101000000Z") == -631_152_000)
  #expect(try seconds(0x18, "21260101000000Z") == 4_922_899_200)
  #expect(try seconds(0x18, "20240229120000Z") == 1_709_208_000)
  for bad in ["2026010100000Z", "20261301000000Z", "20260101000000", "2026010100000aZ", "20260132000000Z"] {
    #expect(throws: CertificateError.malformed) { try seconds(0x18, bad) }
  }
}

@Test func derIsReadStrictly() throws {
  // Definite, minimal lengths only.
  var ok = DERReader([0x30, 0x81, 0x80] + [UInt8](repeating: 0, count: 128))
  #expect((try? ok.next()) != nil)
  for bad: [UInt8] in [[0x30, 0x81, 0x05, 1, 2, 3, 4, 5], [0x30, 0x80, 0, 0], [0x30, 0x82, 0x00, 0x90], [0x30, 0x05, 1], [0x30], [0x1f, 0x00]] {
    var r = DERReader(bad)
    #expect((try? r.next()) == nil, "\(bad)")
  }
  // Integers: minimal, non-negative.
  let r = DERReader([0x02, 0x01, 0x00, 0x02, 0x02, 0x00, 0x7f, 0x02, 0x01, 0x80, 0x02, 0x02, 0x00, 0x80, 0x02, 0x03, 0x00, 0x00, 0x80])
  var s = r
  var results: [[UInt8]?] = []
  while !s.atEnd { results.append(r.unsigned(try s.next())) }
  #expect(results.count == 5)
  #expect(results[0] == [0] && results[1] == nil && results[2] == nil && results[3] == [0x80] && results[4] == nil)
  // A certificate cut anywhere, or with a byte added, doesn't parse.
  let good = try der("ec.cert.pem")
  for cut in [0, 1, 4, 50, good.count / 2, good.count - 1] { #expect(throws: CertificateError.malformed) { _ = try Certificate(der: Array(good[0..<cut])) } }
  #expect(throws: CertificateError.malformed) { _ = try Certificate(der: good + [0]) }
}

@Test func pemAndBase64() throws {
  #expect(Base64.decode(Array("aGVsbG8=".utf8)[...]) == Array("hello".utf8))
  #expect(Base64.decode(Array("aGVs\nbG8gd29ybGQ=".utf8)[...]) == Array("hello world".utf8))
  #expect(Base64.decode(Array("aGVsbG8".utf8)[...]) == Array("hello".utf8))
  #expect(Base64.decode(Array("aG=Vs".utf8)[...]) == nil)
  #expect(Base64.decode(Array("aGV*".utf8)[...]) == nil)
  let bundle = try pem("roots.pem")
  #expect(PEM.certificates(bundle)?.count == 2)
  #expect(PEM.certificates(name("# a comment\n") + bundle + name("trailing text"))?.count == 2)
  #expect(PEM.certificates(name("-----BEGIN CERTIFICATE-----\n!!!\n-----END CERTIFICATE-----")) == nil)
  #expect(PEM.certificates([])?.count == 0)
  #expect(try TrustStore(pem: []).count == 0)
}
