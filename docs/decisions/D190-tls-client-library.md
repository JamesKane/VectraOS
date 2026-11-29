# D190. TLS 1.3 is a client library that a protocol service links, over a dialed connection; the primitives it lacks join crypto/lib with it as their first user; the root store is a PEM file in the image (2026-11-28, decided; V6g item 11; extends D89, D138)

V6g's item 11 brings a first-party TLS 1.3 client ahead of V10: `webfs`
(V11), the Ghost's providers and every protocol service of
`docs/apps.md` need HTTPS, and nothing in the tree speaks it.

## Placement: a library, not a `/net/tls` file service

- **`system/tls/lib` is a Swift library (module `TLS`).** A protocol
  service links it, dials with `Namespace.dial` (dial(2)), and wraps the
  connection's `data` in a `TLSConnection`: `read` and `write` give the
  application bytes, and the records, the handshake and the keys are
  inside. The state machine under it is sans-IO (`TLSClient`: bytes in,
  bytes out), so the host tests drive it without a network.
- **Plan 9's `/net/tls`** (a clone, a `ctl` that takes the keys the user
  process negotiated, and a `data` that does the records) was rejected.
  Its handshake is in the process anyway (libsec's `tlsClient`), so the
  file service would add a second hop and a second object (principle 1)
  for the record layer alone, and it would put the traffic keys in a
  server another process opens. Here the keys live in the one process
  that holds the connection, which is a service (`docs/apps.md` §3 rule
  1): no application links the library or holds a socket.
- **The client holds no long-term secret,** so factotum has no part in
  it: an ephemeral key is made for each handshake from the CPRNG and
  dropped with the connection. Client certificates, which would put a
  key in factotum, are unsupported (below), and come with a user.

## Primitives: with their first user (D138), checked as D89's are

AES-GCM (128- and 256-bit keys, on the AES core of D153; the client offers
the 128-bit suite and ChaCha20-Poly1305), SHA-384 (for certificate
signatures only: the transcript is SHA-256's), HKDF, P-256 (ECDH, and
ECDSA verification) and RSA verification (PKCS#1 v1.5 and PSS) join
`crypto/lib` in this change, each checked on the host
against 9front's libsec (vendored unchanged with its libmp, MIT) and
Wycheproof's vectors (committed subsets in `data/wycheproof`). Secrets go
through constant-time code only: AES is the bitsliced core, GHASH is
carry-less by masks, P-256's scalar multiple is a fixed-window ladder over
a constant-time field. Verification touches only public values and is not
constant time.

## The root store

- **A file of PEM certificates, `/lib/tls/roots.pem`,** in bootfs, read by
  the service that links the library and given to it as a `TrustStore`.
  PEM is the form every tool makes and a human can check with `cat`;
  the parser is a base64 decoder and the X.509 reader the library has
  already. A DER bundle would need a tool of ours to make it.
- **An image ships no roots by default.** Which authorities the system
  trusts is the owner's policy, not the library's; the test image adds
  the test root alone. `vx` takes the file the owner chooses.

## The profile, in short

TLS 1.3 only; `TLS_AES_128_GCM_SHA256` and `TLS_CHACHA20_POLY1305_SHA256`;
x25519 and secp256r1, both shares in the first message, so no
HelloRetryRequest is needed (and none is handled); server signatures
`ecdsa_secp256r1_sha256` and `rsa_pss_rsae_sha256/384/512`; certificate
signatures RSA PKCS#1 v1.5 and ECDSA over SHA-256/384/512 with RSA or P-256
issuers; server name (not for an IP address) and ALPN; no 0-RTT, no
resumption, no client certificates, no renegotiation. The full list, and
what is unsupported (P-384, AES-256-GCM, TLS 1.2, revocation, name
constraints), is tls(2).

## Checks

- Host: RFC 8448's simple 1-RTT trace (the traffic secrets, the server's
  RSA-PSS CertificateVerify and Finished, the client Finished record and the
  application records, byte for byte); `openssl s_server` as the reference
  server for each group and suite, P-256 and RSA certificates, an
  intermediate, ALPN, and each failure for its own reason (name, root, expiry,
  no common group); a chain test over a committed PKI for the chain's other
  faults (changed signature, no CA, path length, order, depth, time).
- The primitives: Wycheproof (AES-GCM, ECDH, ECDSA, RSA PKCS#1 and PSS) and
  libsec, as above.
- Target: `boot-tls` runs the same client as Embedded Swift (bin/tls-test)
  against three `openssl s_server` on the host through QEMU's user network:
  data both ways, a wrong name, an untrusted root and the same server once
  its root is trusted.

## Not decided here

Revocation (OCSP, CRLs), certificate transparency, session tickets and
0-RTT, and the system's list of roots, which is the owner's policy: the
library takes whatever PEM it is given.

Rejected: a `/net/tls` file service; a TLS library per service; roots
compiled into the library; OpenSSL or BearSSL on the device (D4).

Covers: system/tls, crypto/lib, crypto/oracles/9front, data/wycheproof,
the TLS check in launch's native test. Tests: TLSTests and CryptoTests on
the host (RFC 8448, a handshake against `openssl s_server`), and the boot
that runs the TLS check against a server on the host.
