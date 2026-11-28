# Wycheproof test vectors: HMAC-SHA-256, PBKDF2-HMAC-SHA-256, ChaCha20-Poly1305, X25519, Ed25519

Data, not code (principle 29): Project Wycheproof's vectors, which
`crypto/tests` checks our algorithms against, valid and invalid
cases alike (truncated tags, edge-case keys and lengths). They keep their
own license (`LICENSE`, Apache 2.0, copied from the same commit) and are
unmodified.

| File | From | sha256 (first 16) |
|---|---|---|
| `hmac_sha256_test.json` | github.com/C2SP/wycheproof, commit 7a325932231bd7a724c791c8b0d65ea4d6d2f435, `testvectors_v1/hmac_sha256_test.json` | 2d201cfa61d1bf95 |
| `pbkdf2_hmacsha256_test.json` | the same commit, `testvectors_v1/pbkdf2_hmacsha256_test.json` | 1bf37af2cefe40c8 |
| `chacha20_poly1305_test.json` | the same commit, `testvectors_v1/chacha20_poly1305_test.json` (fetched 2026-10-14, N1a) | fe61d25f90e1bde4 |
| `x25519_test.json` | the same commit, `testvectors_v1/x25519_test.json` (fetched 2026-10-14, N1a) | 35c3f5231cf25cc6 |
| `ed25519_test.json` | the same commit, `testvectors_v1/ed25519_test.json` (fetched 2026-10-14, N1a) | 752d2ea7d7c6cf47 |
| `aes_gcm_test.json` | the same commit, `testvectors_v1/aes_gcm_test.json`, whole (213 KB; fetched 2026-11-28, D190) | 985e5ecc172e181e |
| `LICENSE` | the same commit, `LICENSE` | 58d1e17ffe5109a7 |

Fetched 2026-10-13. The implementations (`crypto/lib/HMAC.swift`,
`crypto/lib/PBKDF2.swift`, `crypto/lib/ChaCha20.swift`,
`crypto/lib/X25519.swift`, `crypto/lib/Ed25519.swift`) are ours, from
RFC 2104, RFC 8018, RFC 8439, RFC 7748 and RFC 8032; no code was taken
from the repository.

## P-256 and RSA vectors (D190)

The same commit (7a325932231bd7a724c791c8b0d65ea4d6d2f435), `testvectors_v1/`, fetched 2026-11-28. Two are compacted and so are not byte-identical
to the source: the redundant key encodings (`publicKeyPem`, `publicKeyDer`, `keyJwk`) are dropped from the ECDSA and 4096-bit RSA files (the tests use
the raw key fields), and the 4096-bit RSA file lost no case (it has 7 valid, 251 invalid, 1 acceptable). The others are unmodified.

| File | From | sha256 (first 16) |
|---|---|---|
| `ecdh_secp256r1_ecpoint_test.json` | `ecdh_secp256r1_ecpoint_test.json`, unmodified | 648f16d077caf240 |
| `ecdsa_secp256r1_sha256_test.json` | `ecdsa_secp256r1_sha256_test.json`, compacted with `jq -c 'del(.testGroups[].publicKeyPem, .testGroups[].publicKeyDer, .testGroups[].publicKey.pem)'` (all 484 cases) | 644d8d38613b68f9 |
| `rsa_signature_2048_sha256_test.json` | `rsa_signature_2048_sha256_test.json`, unmodified | 94a917b01ff50fb8 |
| `rsa_pss_2048_sha256_mgf1_32_test.json` | `rsa_pss_2048_sha256_mgf1_32_test.json`, unmodified | 7f6efafc160f4816 |
| `rsa_signature_4096_sha512_test.json` | `rsa_signature_4096_sha512_test.json`, `jq -c 'del(.testGroups[].publicKeyPem, .testGroups[].keyJwk, .testGroups[].publicKeyDer) \| .testGroups[].tests \|= ([.[]\|select(.result!="valid")] + ([.[]\|select(.result=="valid")]\|.[0:12]))'` | 7fbcd4282ea8d7f9 |

The implementations (`crypto/lib/Field256.swift`, `P256.swift`, `RSA.swift`) are ours, from FIPS 186-4, SEC 2, RFC 8017 and
Renes, Costello and Batina's paper; no code was taken from the repository.
