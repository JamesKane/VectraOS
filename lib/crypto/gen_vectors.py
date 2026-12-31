# SPDX-License-Identifier: BSD-2-Clause
# Writes test_vectors.h from a second implementation: the system's OpenSSL
# libcrypto, called through ctypes, and Python's hmac. Nothing here runs in the
# build. The output is committed; run it again only to add cases:
#
#   python3 lib/crypto/gen_vectors.py /opt/homebrew/lib/libcrypto.dylib
#   clang-format -i lib/crypto/test_vectors.h
#
# Inputs come from a fixed seed, so the same OpenSSL gives the same file.
import ctypes as C
import hashlib
import hmac
import os
import random
import sys

P = 2**255 - 19


class Ssl:
    def __init__(self, path):
        lib = self.lib = C.CDLL(path)
        lib.OpenSSL_version.restype = C.c_char_p
        lib.OpenSSL_version.argtypes = [C.c_int]
        for name in ("EVP_PKEY_new_raw_private_key", "EVP_PKEY_new_raw_public_key",
                     "EVP_PKEY_CTX_new", "EVP_CIPHER_CTX_new", "EVP_chacha20_poly1305",
                     "EVP_chacha20", "EVP_MAC_fetch", "EVP_MAC_CTX_new"):
            getattr(lib, name).restype = C.c_void_p
        v = C.c_void_p
        n = C.c_size_t
        i = C.c_int
        lib.EVP_PKEY_new_raw_private_key.argtypes = [i, v, C.c_char_p, n]
        lib.EVP_PKEY_new_raw_public_key.argtypes = [i, v, C.c_char_p, n]
        lib.EVP_PKEY_get_raw_public_key.argtypes = [v, C.c_char_p, C.POINTER(n)]
        lib.EVP_PKEY_CTX_new.argtypes = [v, v]
        lib.EVP_PKEY_derive_init.argtypes = [v]
        lib.EVP_PKEY_derive_set_peer.argtypes = [v, v]
        lib.EVP_PKEY_derive.argtypes = [v, C.c_char_p, C.POINTER(n)]
        lib.EVP_CipherInit_ex.argtypes = [v, v, v, C.c_char_p, C.c_char_p, i]
        lib.EVP_CipherUpdate.argtypes = [v, C.c_char_p, C.POINTER(i), C.c_char_p, i]
        lib.EVP_CipherFinal_ex.argtypes = [v, C.c_char_p, C.POINTER(i)]
        lib.EVP_CIPHER_CTX_ctrl.argtypes = [v, i, i, v]
        lib.EVP_MAC_fetch.argtypes = [v, C.c_char_p, C.c_char_p]
        lib.EVP_MAC_CTX_new.argtypes = [v]
        lib.EVP_MAC_init.argtypes = [v, C.c_char_p, n, v]
        lib.EVP_MAC_update.argtypes = [v, C.c_char_p, n]
        lib.EVP_MAC_final.argtypes = [v, C.c_char_p, C.POINTER(n), n]

    def version(self):
        return self.lib.OpenSSL_version(0).decode()

    def _private(self, key):
        k = self.lib.EVP_PKEY_new_raw_private_key(1034, None, key, 32)  # NID_X25519
        assert k
        return k

    def public(self, key):
        out, n = C.create_string_buffer(32), C.c_size_t(32)
        assert self.lib.EVP_PKEY_get_raw_public_key(self._private(key), out, C.byref(n)) == 1
        return out.raw

    def dh(self, key, peer):
        """None when OpenSSL refuses the shared secret, as it does an all-zero one."""
        ctx = self.lib.EVP_PKEY_CTX_new(self._private(key), None)
        other = self.lib.EVP_PKEY_new_raw_public_key(1034, None, peer, 32)
        assert ctx and other
        assert self.lib.EVP_PKEY_derive_init(ctx) == 1
        assert self.lib.EVP_PKEY_derive_set_peer(ctx, other) == 1
        out, n = C.create_string_buffer(32), C.c_size_t(32)
        if self.lib.EVP_PKEY_derive(ctx, out, C.byref(n)) != 1:
            return None
        return out.raw

    def _cipher(self, cipher, key, iv, data, ad=None):
        ctx = self.lib.EVP_CIPHER_CTX_new()
        assert self.lib.EVP_CipherInit_ex(ctx, cipher, None, key, iv, 1) == 1
        n = C.c_int()
        if ad:
            assert self.lib.EVP_CipherUpdate(ctx, None, C.byref(n), ad, len(ad)) == 1
        out = C.create_string_buffer(len(data) + 64)
        total = 0
        if data:
            assert self.lib.EVP_CipherUpdate(ctx, out, C.byref(n), data, len(data)) == 1
            total = n.value
        rest = C.create_string_buffer(64)
        assert self.lib.EVP_CipherFinal_ex(ctx, rest, C.byref(n)) == 1
        return out.raw[:total], ctx

    def seal(self, key, nonce, ad, plain):
        out, ctx = self._cipher(self.lib.EVP_chacha20_poly1305(), key, nonce, plain, ad)
        tag = C.create_string_buffer(16)
        assert self.lib.EVP_CIPHER_CTX_ctrl(ctx, 0x10, 16, C.cast(tag, C.c_void_p)) == 1
        return out + tag.raw

    def chacha20(self, key, counter, nonce, data):
        iv = counter.to_bytes(4, "little") + nonce
        return self._cipher(self.lib.EVP_chacha20(), key, iv, data)[0]

    def poly1305(self, key, data):
        mac = self.lib.EVP_MAC_fetch(None, b"POLY1305", None)
        ctx = self.lib.EVP_MAC_CTX_new(mac)
        assert self.lib.EVP_MAC_init(ctx, key, 32, None) == 1
        assert self.lib.EVP_MAC_update(ctx, data, len(data)) == 1
        out, n = C.create_string_buffer(16), C.c_size_t()
        assert self.lib.EVP_MAC_final(ctx, out, C.byref(n), 16) == 1
        return out.raw


def hmac256(key, data):
    return hmac.new(key, data, hashlib.sha256).digest()


def hkdf(salt, ikm, info, length):
    prk = hmac256(salt, ikm)
    out, t = b"", b""
    for i in range(1, 256):
        if len(out) >= length:
            break
        t = hmac256(prk, t + info + bytes([i]))
        out += t
    return out[:length]


def cstr(b):
    return '"%s"' % b.hex()


def table(out, name, fields, rows):
    out.append("static const struct {\n    const char *%s;\n} %s[] = {"
               % (", *".join(fields), name))
    for row in rows:
        out.append("    {%s}," % ", ".join(cstr(x) for x in row))
    out.append("};\n")


def main():
    ssl = Ssl(sys.argv[1])
    rng = random.Random(0x56454354)

    def some(n):
        return rng.randbytes(n)

    out = ["// SPDX-License-Identifier: BSD-2-Clause",
           "// Written by gen_vectors.py from %s and Python's hmac. Hex strings." % ssl.version(),
           "#pragma once\n"]

    # X25519: random pairs, then coordinates that are not canonical.
    rows = []
    for _ in range(64):
        a, b = some(32), some(32)
        pa, pb = ssl.public(a), ssl.public(b)
        rows.append((a, pa, pb, ssl.dh(a, pb)))
    edges = [P + i for i in range(2, 19)]  # p + 2 .. 2^255 - 1
    edges += [2**255 + 9, 2**256 - 1, 9, 2, P - 2]
    for u in edges:
        a = some(32)
        peer = u.to_bytes(32, "little")
        shared = ssl.dh(a, peer)
        if shared is not None:
            rows.append((a, ssl.public(a), peer, shared))
    table(out, "x25519_vectors", ["key", "public_key", "peer", "shared"], rows)

    # Points of low order: the shared secret is all zero, and OpenSSL refuses it.
    low = [bytes(32), (1).to_bytes(32, "little"),
           bytes.fromhex("e0eb7a7c3b41b8ae1656e3faf19fc46ada098deb9c32b1fd866205165f49b800"),
           bytes.fromhex("5f9c95bca3508c24b1d0b1559c83ef5b04445cc4581c8e86d8224eddd09f1157")]
    low += [(P + d).to_bytes(32, "little") for d in (-1, 0, 1)]
    low += [bytes(p[:31]) + bytes([p[31] | 0x80]) for p in low]
    for point in low:
        assert ssl.dh(some(32), point) is None, point.hex()
    table(out, "low_order_vectors", ["point"], [(p,) for p in low])

    lengths = [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 255, 256, 257]
    lengths += [rng.randrange(600) for _ in range(20)]
    rows = []
    for n in lengths:
        key, nonce, ad = some(32), some(12), some(rng.choice([0, 1, 12, 16, 17, 32, 40]))
        plain = some(n)
        rows.append((key, nonce, ad, plain, ssl.seal(key, nonce, ad, plain)))
    table(out, "aead_vectors", ["key", "nonce", "ad", "plain", "sealed"], rows)

    rows = []
    for n in (1, 64, 65, 200):
        for counter in (0, 1, 0xffffff00):
            key, nonce, plain = some(32), some(12), some(n)
            rows.append((key, counter.to_bytes(4, "big"), nonce, plain,
                         ssl.chacha20(key, counter, nonce, plain)))
    table(out, "chacha_vectors", ["key", "counter", "nonce", "plain", "cipher"], rows)

    # Poly1305: random, and keys and messages of all ones, which carry furthest.
    rows = []
    for n in lengths:
        key, message = some(32), some(n)
        rows.append((key, message, ssl.poly1305(key, message)))
    for n in (1, 15, 16, 17, 32, 48, 64, 240):
        for key in (b"\xff" * 32, b"\xff" * 16 + bytes(16), bytes(16) + b"\xff" * 16):
            message = b"\xff" * n
            rows.append((key, message, ssl.poly1305(key, message)))
    # r = 1 and r = 2 with blocks at and around 2^130 - 5: the final reduction.
    for r in (1, 2, 4):
        for low in range(0xf0, 0x100):
            key = r.to_bytes(16, "little") + some(16)
            message = bytes([low]) + b"\xff" * 15
            for tail in (b"", b"\xff" * 16, b"\xff" * 32):
                rows.append((key, message + tail, ssl.poly1305(key, message + tail)))
    table(out, "poly1305_vectors", ["key", "message", "tag"], rows)

    rows = []
    for n in (0, 1, 31, 32, 33, 64, 65, 100):
        key, data = some(n), some(rng.randrange(200))
        rows.append((key, data, hmac256(key, data)))
    table(out, "hmac_vectors", ["key", "data", "mac"], rows)

    rows = []
    for n in (1, 31, 32, 33, 64, 96, 255):
        salt, ikm, info = some(rng.randrange(80)), some(rng.randrange(80)), some(rng.randrange(40))
        rows.append((salt, ikm, info, hkdf(salt, ikm, info, n)))
    table(out, "hkdf_vectors", ["salt", "ikm", "info", "okm"], rows)

    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "test_vectors.h"), "w") as f:
        f.write("\n".join(out))


if __name__ == "__main__":
    main()
