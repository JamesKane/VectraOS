# Crypto

Our cryptography, from published specifications (principle 28, D4,
D89), lifted from todhchai.

## What there is

`TDCrypto` (`crypto/lib`, tier 0, compiled `-O` in every build):

| | From | Used by |
|---|---|---|
| `BLAKE3` | the BLAKE3 specification | Taisce's block checksums (first 128 bits), keyed on an encrypted volume |
| `SHA256` | FIPS 180-4 | HMAC, PBKDF2 |
| `SHA512` | FIPS 180-4 | Ed25519 |
| `ChaCha20`, `Poly1305` | RFC 8439 (ChaCha20 four blocks at a time in SIMD4's lanes, as BLAKE3's chunks) | the AEAD below |
| `ChaCha20Poly1305` | RFC 8439 §2.8 | Noise IK's cipher (cpu's transport, D77) |
| `X25519` | RFC 7748 §5 (the ladder, swaps by mask), over `Field25519` | Noise IK's exchange; factotum's `proto=noise-ik` key |
| `Ed25519` | RFC 8032 §5.1 (cofactorless verify, S < L enforced), over `Edwards25519` and `Scalar25519` | (signing, later) |
| `HMACSHA256` | RFC 2104 | Noise IK's HKDF; PBKDF2 |
| `PBKDF2.sha256` | RFC 8018 §5.2 | an encrypted volume's passphrase slots |
| `AES256`, `AESXTS` | FIPS 197, IEEE 1619 (four blocks at a time, constant-time bitsliced S-boxes; the CPU's instructions through `crypto/accel`) | Taisce's encrypted volumes (D153) |
| `SHA384` | FIPS 180-4 §6.5 (`SHA512`'s compression from another initial value) | the TLS 1.3 client's certificate signatures (D190) |
| `AESGCM` | NIST SP 800-38D, AES-128 and AES-256, 96-bit nonces (the bitsliced core; GHASH by masks, no table) | the TLS 1.3 client's records (D190) |
| `HKDFSHA256` | RFC 5869 | the TLS 1.3 client's key schedule (D190) |
| `P256` (`Field256`) | SEC 2 secp256r1, FIPS 186-4; ECDH and public keys. A scalar multiple is 4-bit windows over Renes, Costello and Batina's complete projective formulas (eprint 2015/1060 alg. 4), the table read by masks over all 16 entries, over a Montgomery field of four 64-bit limbs whose carries are bit arithmetic | the TLS 1.3 client's ECDHE (D190) |
| `ECDSAP256` | FIPS 186-4 §6.4.2 verification (public values only, so not constant time) | the TLS 1.3 client's certificate chains and CertificateVerify (D190) |
| `RSAPublicKey` | RFC 8017 RSASSA-PKCS1-v1_5 and RSASSA-PSS verification, 1024 to 4096-bit moduli, exponents 3 to 2^32 - 1; the encoded message is rebuilt and compared whole, never parsed (public values only) | the TLS 1.3 client's certificate chains and CertificateVerify (D190) |
| `McCallumRelyea` | McCallum and Relyea's exchange (Tang's), over `Edwards25519`; the server's key a multiple of 8 | an encrypted volume's swarm slots, and the member's answer (factotum's `proto=mcr`) |
| `constantTimeEqual` | | comparing tags and proofs: never compare secrets with `==` |

A primitive comes with its first user, in that change, checked as D89 says (D138).

## Testing

Test vectors are data with provenance, unmodified: `data/blake3`,
`data/nist-cavp` (CAVP's SHA-256 and SHA-512 short and long messages and
the Monte Carlo tests), `data/wycheproof` (Wycheproof's HMAC-SHA-256,
PBKDF2-HMAC-SHA-256, ChaCha20-Poly1305, X25519 and Ed25519, valid and
invalid cases). `crypto/tests` runs all of
them, computes the algorithms' constants again from their definitions,
feeds inputs in pieces across the padding's boundaries, and compares with
9front's libsec on random inputs: every primitive but Ed25519 and BLAKE3,
which libsec lacks (D89). The oracle is `crypto/oracles/9front`: libsec's
files unchanged (9front `228167f32`, MIT), `os.h` (Plan 9's types on
Linux) and `oracle.c`, linked only into the tests, never the device.
AES's vectors are CAVP's ECB known answers and its XTSGenAES256
vectors (`data/nist-cavp`), and its circuit gives every S-box value the
definition does; the software and the instructions are each checked.
`OracleTests.swift` puts libsec through the same published vectors
first, so a fault in the shim fails there. `TODHCHAI_CRYPTO_CASES=N` runs
N random cases instead of 300. `user/test/swift/CryptoSuite.swift`
checks one vector of each in the Embedded build, on each arch (boot-smoke).

`Field25519` (mod 2^255 - 19, X25519's and Ed25519's) is five 51-bit
limbs whose 128-bit products come from `multipliedFullWidth`: tier 0
links no compiler-rt, and a 128-bit multiply could become a call to
`__multi3` (checked: no `*ti3` symbol in the objects on any arch).
Ed25519's points are extended coordinates with the complete addition;
a scalar multiple reads its 4-bit windows' table by masks over all 16
entries. Its scalars mod L are 64-bit words reduced by Barrett's method;
`crypto/tests` checks them against a long division. McCallum-Relyea has
no published vectors: its tests check that the secret recovered is the
one bound, that another key's answer isn't, and that a request with a
small-order part gets the same answer as without it.

P-256, ECDSA and RSA (D190) are checked against Wycheproof's
`ecdh_secp256r1_ecpoint`, `ecdsa_secp256r1_sha256`,
`rsa_signature_2048_sha256`, `rsa_signature_4096_sha512` (invalid cases
and a subset of the valid ones) and `rsa_pss_2048_sha256_mgf1_32` files,
RFC 5903's key pair, and 9front's libsec: `ecmul` for random scalars and
points (public keys and shared secrets), `ecdsasign` (our verifier takes
its signatures, and refuses them once a bit of r, s, the digest or the key
changes, as `ecdsaverify` does) and `rsaencrypt`'s raw public operation
on random 1024 to 4096-bit moduli and four kinds of exponent. libsec
builds `jacobian.c` and `secp256r1.c` from `.mp` files with Plan 9's `mp`
tool, which isn't ported: `oracle_pk.c` writes both out by hand from the
vendored `.mp` sources, on libmp's modular operations (libmp, 9front
`e4873f075`, MIT, unchanged beside it). The ECDSA test reads Wycheproof's
DER signatures itself, strictly, so the BER-encoded and mistyped ones are
refused by its reader and the rest by `verify`. libsec is checked first on
known answers (`libsecsPublicKeyOracleKnowsTheKnownAnswers`).
`CryptoSuite` checks one case of each in the Embedded build.

Constant time of P-256's secret path (an ephemeral private key's scalar
multiple, `P256Group.multiply`): the code has no branch or index on the
scalar by construction (masks only; the field's carries and its final
subtraction are bit arithmetic). Checked on the arm64 Embedded object
(`-Osize`, the user build's flags) with `llvm-objdump -d`: `multiply`,
`add`, `Mont256.mul`, `add`, `sub` and `reduce` hold no division and
no conditional branch but the loop counters, the array bounds checks
(on public indices) and the one-time initializer's token; the 16-entry
table read is `csel`s over every entry. `pow`, which does branch, only
raises to the public exponents p - 2 and n - 2. No timing harness yet
(below).

AES-GCM, SHA-384 and HKDF (D190) are checked against the GCM specification's
and FIPS 180's and RFC 5869's examples, every Wycheproof AES-GCM case with a
12-byte IV and a 128-bit tag (other IV lengths and 192-bit keys aren't
supported), and libsec on random inputs. libsec's `aes_gcm.c` is compiled
through `aes_gcm_plan9.c`, which gives it Plan 9's 32-bit `long` (its mask
`((long)Y << 31-k) >> 31` is wrong on a 64-bit one) and leaves the file
unchanged. libsec's GHASH is a table indexed by the data; ours is not.

Still to come for the riskiest code: a timing harness for constant
time in CI, and an external review before anything ships TLS.
