// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import TDCrypto

/// Crypto (D89) built as Embedded Swift and run on the target: one
/// published vector each, BLAKE3's, FIPS 180's, RFC 4231's, RFC 8439's,
/// RFC 7748's, RFC 8032's, RFC 7914's, FIPS 197's and CAVP's XTS.
/// CryptoTests runs all of their suites and libsec's oracle on the host;
/// this checks the code as built here, with no compiler-rt (a 128-bit
/// multiply would fail the link).
enum CryptoSuite {
    static func run() {
        hashes()
        ciphers()
        curves()
        tls()
        publicKeys()
        print("swift: crypto passed")
    }

    static func hashes() {
        // The empty input, and 1,025 bytes of the vectors' 0...250 pattern (two chunks).
        let empty: [UInt8] = [0xaf, 0x13, 0x49, 0xb9, 0xf5, 0xf9, 0xa1, 0xa6, 0xa0, 0x40, 0x4d, 0xea, 0x36, 0xdc, 0xc9, 0x49]
        check(BLAKE3.hash([], count: 16) == empty, "blake3, empty")
        let input = (0..<1025).map { UInt8($0 % 251) }
        let expected: [UInt8] = [0xd0, 0x02, 0x78, 0xae, 0x47, 0xeb, 0x27, 0xb3, 0x4f, 0xae, 0xcf, 0x67, 0xb4, 0xfe, 0x26, 0x3f]
        check(BLAKE3.hash(input, count: 16) == expected, "blake3, two chunks")
        check(SHA256.hash(Array("abc".utf8)) == [0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
                                                 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad],
              "sha256, abc")
        check(HMACSHA256.authenticate(Array("what do ya want for nothing?".utf8), key: Array("Jefe".utf8))
                == [0x5b, 0xdc, 0xc1, 0x46, 0xbf, 0x60, 0x75, 0x4e, 0x6a, 0x04, 0x24, 0x26, 0x08, 0x95, 0x75, 0xc7,
                    0x5a, 0x00, 0x3f, 0x08, 0x9d, 0x27, 0x39, 0x83, 0x9d, 0xec, 0x58, 0xb9, 0x64, 0xec, 0x38, 0x43],
              "hmac, RFC 4231 case 2")
        // FIPS 180-2's "abc", SHA-512's first and last 8 bytes.
        let abc512 = SHA512.hash(Array("abc".utf8))
        check(abc512.count == 64 && abc512.prefix(8) == [0xdd, 0xaf, 0x35, 0xa1, 0x93, 0x61, 0x7a, 0xba]
                && abc512.suffix(8) == [0x2a, 0x9a, 0xc9, 0x4f, 0xa5, 0x4c, 0xa4, 0x9f], "sha512, abc")
        let dk = PBKDF2.sha256(password: Array("passwd".utf8), salt: Array("salt".utf8), iterations: 1, length: 16)
        check(dk == [0x55, 0xac, 0x04, 0x6e, 0x56, 0xe3, 0x08, 0x9f, 0xec, 0x16, 0x91, 0xc2, 0x25, 0x44, 0xb6, 0x05],
              "pbkdf2, RFC 7914")
    }

    static func ciphers() {
        // RFC 8439 §2.3.2's block (its first 8 bytes) and §2.5.2's tag.
        let block = ChaCha20.block(key: (0..<32).map { UInt8($0) }, counter: 1,
                                   nonce: [0, 0, 0, 9, 0, 0, 0, 0x4a, 0, 0, 0, 0])
        check(block.prefix(8) == [0x10, 0xf1, 0xe7, 0xe4, 0xd1, 0x3b, 0x59, 0x15], "chacha20, RFC 8439")
        let polyKey: [UInt8] = [0x85, 0xd6, 0xbe, 0x78, 0x57, 0x55, 0x6d, 0x33, 0x7f, 0x44, 0x52, 0xfe, 0x42, 0xd5, 0x06, 0xa8,
                                0x01, 0x03, 0x80, 0x8a, 0xfb, 0x0d, 0xb2, 0xfd, 0x4a, 0xbf, 0xf6, 0xaf, 0x41, 0x49, 0xf5, 0x1b]
        check(Poly1305.authenticate(Array("Cryptographic Forum Research Group".utf8), key: polyKey)
                == [0xa8, 0x06, 0x1d, 0xc1, 0x30, 0x51, 0x36, 0xc6, 0xc2, 0x2b, 0x8b, 0xaf, 0x0c, 0x01, 0x27, 0xa9],
              "poly1305, RFC 8439")
        // The AEAD round trip, and a changed byte refused.
        let key = (0..<32).map { UInt8($0) }, nonce = [UInt8](repeating: 7, count: 12)
        let message = Array("the one ring".utf8), aad: [UInt8] = [1, 2, 3]
        var sealed = ChaCha20Poly1305.seal(message, key: key, nonce: nonce, aad: aad)
        check(ChaCha20Poly1305.open(sealed, key: key, nonce: nonce, aad: aad) == message, "chacha20-poly1305 opens")
        sealed[0] ^= 1
        check(ChaCha20Poly1305.open(sealed, key: key, nonce: nonce, aad: aad) == nil, "and refuses a changed byte")
        // FIPS 197 appendix C.3 (AES-256), and XTSGenAES256's first case
        // (data/nist-cavp), in software and, where this CPU has them, in
        // its instructions; then a 4 KiB unit both ways, which must agree.
        let aes = AES256(key: (0..<32).map { UInt8($0) })
        let plain = (0..<16).map { UInt8($0 * 0x11) }
        let cipher: [UInt8] = [0x8e, 0xa2, 0xb7, 0xca, 0x51, 0x67, 0x45, 0xbf, 0xea, 0xfc, 0x49, 0x90, 0x4b, 0x49, 0x60, 0x89]
        check(aes.encrypt(plain) == cipher && aes.decrypt(cipher) == plain, "aes-256, FIPS 197")
        let xts = AESXTS(key: [0xef, 0x01, 0x0c, 0xa1, 0xa3, 0x66, 0x3e, 0x32, 0x53, 0x43, 0x49, 0xbc, 0x0b, 0xae, 0x62, 0x23,
                               0x2a, 0x15, 0x73, 0x34, 0x85, 0x68, 0xfb, 0x9e, 0xf4, 0x17, 0x68, 0xa7, 0x67, 0x4f, 0x50, 0x7a,
                               0x72, 0x7f, 0x98, 0x75, 0x53, 0x97, 0xd0, 0xe0, 0xaa, 0x32, 0xf8, 0x30, 0x33, 0x8c, 0xc7, 0xa9,
                               0x26, 0xc7, 0x73, 0xf0, 0x9e, 0x57, 0xb3, 0x57, 0xcd, 0x15, 0x6a, 0xfb, 0xca, 0x46, 0xe1, 0xa0])
        let xtsCipher: [UInt8] = [0xca, 0x20, 0xc5, 0x5e, 0x8d, 0xc1, 0x49, 0x68, 0x7d, 0x25, 0x41, 0xde, 0x39, 0xc3, 0xdf, 0x63,
                                  0x00, 0xbb, 0x5a, 0x16, 0x3c, 0x10, 0xce, 0xd3, 0x66, 0x6b, 0x13, 0x57, 0xdb, 0x8b, 0xd3, 0x9d]
        for software in AESXTS.hardware ? [true, false] : [true] {
            var data: [UInt8] = [0xed, 0x98, 0xe0, 0x17, 0x70, 0xa8, 0x53, 0xb4, 0x9d, 0xb9, 0xe6, 0xaa, 0xf8, 0x8f, 0x0a, 0x41,
                                0xb9, 0xb5, 0x6e, 0x91, 0xa5, 0xa2, 0xb1, 0x1d, 0x40, 0x52, 0x92, 0x54, 0xf5, 0x52, 0x3e, 0x75]
            xts.encrypt(&data, firstUnit: 187, unitSize: 32, software: software)
            check(data == xtsCipher, software ? "aes-256-xts, CAVP, software" : "aes-256-xts, CAVP, instructions")
        }
        if AESXTS.hardware {
            let unit = (0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 7) }
            var soft = unit, hard = unit
            xts.encrypt(&soft, firstUnit: 1 << 40, software: true)
            xts.encrypt(&hard, firstUnit: 1 << 40)
            check(soft == hard, "aes-256-xts, the instructions and the software agree")
            xts.decrypt(&hard, firstUnit: 1 << 40)
            check(hard == unit, "aes-256-xts decrypts")
        }
    }

    /// What the TLS 1.3 client's primitives are built from (D190): the GCM
    /// specification's test case 2 (AES-128-GCM, zero key, nonce and block),
    /// FIPS 180's SHA-384 of "abc" and RFC 5869's case 1.
    static func tls() {
        let gcm = AESGCM(key: [UInt8](repeating: 0, count: 16))
        let nonce = [UInt8](repeating: 0, count: 12), zero = [UInt8](repeating: 0, count: 16)
        let expected: [UInt8] = [0x03, 0x88, 0xda, 0xce, 0x60, 0xb6, 0xa3, 0x92, 0xf3, 0x28, 0xc2, 0xb9, 0x71, 0xb2, 0xfe, 0x78,
                                 0xab, 0x6e, 0x47, 0xd4, 0x2c, 0xec, 0x13, 0xbd, 0xf5, 0x3a, 0x67, 0xb2, 0x12, 0x57, 0xbd, 0xdf]
        var sealed = gcm.seal(zero, nonce: nonce, aad: [])
        check(sealed == expected && gcm.open(sealed, nonce: nonce, aad: []) == zero, "aes-128-gcm, the specification's case 2")
        sealed[31] ^= 1
        check(gcm.open(sealed, nonce: nonce, aad: []) == nil, "aes-128-gcm refuses a changed tag")
        let abc = SHA384.hash(Array("abc".utf8))
        check(abc.count == 48 && abc.prefix(8) == [0xcb, 0x00, 0x75, 0x3f, 0x45, 0xa3, 0x5e, 0x8b]
                && abc.suffix(8) == [0x58, 0xba, 0xec, 0xa1, 0x34, 0xc8, 0x25, 0xa7], "sha384, abc")
        let prk = HKDFSHA256.extract(salt: (0...12).map { UInt8($0) }, ikm: [UInt8](repeating: 0x0b, count: 22))
        let okm = HKDFSHA256.expand(prk: prk, info: (0xf0...0xf9).map { UInt8($0) }, length: 42)
        check(prk.prefix(4) == [0x07, 0x77, 0x09, 0x36] && okm.prefix(8) == [0x3c, 0xb2, 0x5f, 0x25, 0xfa, 0xac, 0xd5, 0x7a],
              "hkdf-sha256, RFC 5869 case 1")
    }

    /// The TLS 1.3 client's public-key primitives (D190), each one case of
    /// the host tests' vectors: Wycheproof's ECDH, ECDSA P-256 and RSA
    /// (PKCS#1 v1.5 and PSS) cases, and RFC 5903's P-256 key pair.
    static func publicKeys() {
        func bytes(_ hex: String) -> [UInt8] {
            var out: [UInt8] = [], high: UInt8 = 0, odd = false
            for c in hex.utf8 {
                let v = c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x57
                if odd { out.append(high << 4 | v) } else { high = v }
                odd.toggle()
            }
            return out
        }
        // RFC 5903 §8.1: the initiator's private key and its public point.
        let i = bytes("c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433")
        check(P256.publicKey(privateKey: i).map { Array($0[1..<33]).prefix(8) == [0xda, 0xd0, 0xb6, 0x53, 0x94, 0x22, 0x1c, 0xf9] } == true,
              "p-256 public key, RFC 5903")
        // Wycheproof's first ECDH case, and a point off the curve.
        let k = bytes("0612465c89a023ab17855b0a6bcebfd3febb53aef84138647b5352e02c10c346")
        let peer = bytes("0462d5bd3372af75fe85a040715d0f502428e07046868b0bfdfa61d731afe44f26ac333a93a9e70a81cd5a95b5bf8d13990eb741c8c38872b4a07d275a014e30cf")
        check(P256.ecdh(privateKey: k, peerPublic: peer) == bytes("53020d908b0219328b658b525f26780e3ae12bcd952bb25a93bc0895e1714285"),
              "p-256 ecdh, Wycheproof")
        var off = peer
        off[64] ^= 1
        check(P256.ecdh(privateKey: k, peerPublic: off) == nil, "p-256 ecdh refuses a point off the curve")
        // Wycheproof's first ECDSA case, valid, and with one bit of r changed.
        let key = bytes("0404aaec73635726f213fb8a9e64da3b8632e41495a944d0045b522eba7240fad587d9315798aaa3a5ba01775787ced05eaaf7b4e09fc81d6d1aa546e8365d525d")
        let digest = SHA256.hash([])
        let r = bytes("b292a619339f6e567a305c951c0dcbcc42d16e47f219f9e98e76e09d8770b34a"), s = bytes("0177e60492c5a8242f76f07bfe3661bde59ec2a17ce5bd2dab2abebdf89a62e2")
        check(ECDSAP256.verify(publicKey: key, digest: digest, r: r, s: s), "ecdsa p-256 verifies, Wycheproof")
        var bad = r
        bad[31] ^= 1
        check(!ECDSAP256.verify(publicKey: key, digest: digest, r: bad, s: s), "ecdsa p-256 refuses a changed r")
        // Wycheproof's 2048-bit key: a PKCS#1 v1.5 signature and a PSS one of the empty message.
        guard let rsa = RSAPublicKey(modulus: bytes("00a2b451a07d0aa5f96e455671513550514a8a5b462ebef717094fa1fee82224e637f9746d3f7cafd31878d80325b6ef5a1700f65903b469429e89d6eac8845097b5ab393189db92512ed8a7711a1253facd20f79c15e8247f3d3e42e46e48c98e254a2fe9765313a03eff8f17e1a029397a1fa26a8dce26f490ed81299615d9814c22da610428e09c7d9658594266f5c021d0fceca08d945a12be82de4d1ece6b4c03145b5d3495d4ed5411eb878daf05fd7afc3e09ada0f1126422f590975a1969816f48698bcbba1b4d9cae79d460d8f9f85e7975005d9bc22c4e5ac0f7c1a45d12569a62807d3b9a02e5a530e773066f453d1f5b4c2e9cf7820283f742b9d5"), exponent: [1, 0, 1]) else { return check(false, "rsa key") }
        let pkcs = bytes("840f5dac53106dd1f9c57219224cf51289290c42f20466875ba8e830ac5690e541536fcc8ab03b731f82bf66d83f194e7e180b3963ec7a2f3f7904a7ce49aed47da4d4b79421eaf937d301b3e696169297b797c32c076a12be4de0b58e003c5123051a84a10c62f8dac2f42a8640008eb3c7cccd6760ff5b51b689763922582845f048fb8150e5a7a6ca2eccc7bdc85349ad5b26c52137a79fa3fe5c29ab5cd7615013219c1941b6708e9c3c23feff5febaf0c8ebca5750b54e3e6e99a3e876b396f27860b7f3ec4e9191703c6332d944f6f69751167680c79c4f6b57f1cc8755d24b6ec158ccdbacdb23107a33cb6b332516c13274d1f9dccc21dced869e486"), pss = bytes("4f01e0c12b08625ecac89a69231906edf826380f37c959a96690d046316d68ffce9d5c471694fcebfc6b45534864689256e4fc81c78e583f675d0c94b449647451e81beff01a11a516d5e5ce3f1a910437cb8a3a5096b19fb15f4524a35b23d89cdba12cf5b71aac1047b28c562df7c5542c34ce23a182cf7e0e231934b17294799d44877a1d68ef1b8f073619b7618e6b7c22db20030d98cf591ffc3d4da5f58613ecd5ecfc3b40a1d02f40891ca43695cd4c088b05a8054c89c595a47e274816f35384226f74459ee63e25a1bfc03c360490552ec38343f8ace502f065303b00bc0ec320711b211fde92e57feb9013c3609342495ec0d7cabdec21e54acc38")
        check(rsa.verifyPKCS1v15(digest: digest, hash: .sha256, signature: pkcs), "rsa pkcs#1 v1.5 verifies, Wycheproof")
        var tampered = pkcs
        tampered[100] ^= 1
        check(!rsa.verifyPKCS1v15(digest: digest, hash: .sha256, signature: tampered), "rsa pkcs#1 v1.5 refuses a changed signature")
        check(rsa.verifyPSS(digest: digest, hash: .sha256, signature: pss, saltLength: 32), "rsa pss verifies, Wycheproof")
        tampered = pss
        tampered[100] ^= 1
        check(!rsa.verifyPSS(digest: digest, hash: .sha256, signature: tampered, saltLength: 32), "rsa pss refuses a changed signature")
    }

    static func curves() {
        // RFC 7748 §6.1: Alice's public key from her private key (its first 8 bytes).
        let alice: [UInt8] = [0x77, 0x07, 0x6d, 0x0a, 0x73, 0x18, 0xa5, 0x7d, 0x3c, 0x16, 0xc1, 0x72, 0x51, 0xb2, 0x66, 0x45,
                              0xdf, 0x4c, 0x2f, 0x87, 0xeb, 0xc0, 0x99, 0x2a, 0xb1, 0x77, 0xfb, 0xa5, 0x1d, 0xb9, 0x2c, 0x2a]
        check(X25519.publicKey(alice).prefix(8) == [0x85, 0x20, 0xf0, 0x09, 0x89, 0x30, 0xa7, 0x54], "x25519, RFC 7748")
        // RFC 8032 §7.1 TEST 2: the public key, the signature, and its check.
        let seed: [UInt8] = [0x4c, 0xcd, 0x08, 0x9b, 0x28, 0xff, 0x96, 0xda, 0x9d, 0xb6, 0xc3, 0x46, 0xec, 0x11, 0x4e, 0x0f,
                             0x5b, 0x8a, 0x31, 0x9f, 0x35, 0xab, 0xa6, 0x24, 0xda, 0x8c, 0xf6, 0xed, 0x4f, 0xb8, 0xa6, 0xfb]
        let edKey = Ed25519.publicKey(seed: seed)
        let edSignature = Ed25519.sign([0x72], seed: seed)
        check(edKey.prefix(8) == [0x3d, 0x40, 0x17, 0xc3, 0xe8, 0x43, 0x89, 0x5a], "ed25519 key, RFC 8032")
        check(edSignature.prefix(8) == [0x92, 0xa0, 0x09, 0xa9, 0xf0, 0xd4, 0xca, 0xb8], "ed25519 signature, RFC 8032")
        check(Ed25519.verify(edSignature, of: [0x72], publicKey: edKey)
                && !Ed25519.verify(edSignature, of: [0x73], publicKey: edKey), "ed25519 verify, RFC 8032")
    }
}
