# SPDX-License-Identifier: BSD-2-Clause
# Writes test_vectors.h: whole Noise_IK_25519_ChaChaPoly_SHA256 sessions from a
# second implementation, written here over the system's OpenSSL (through
# ../crypto/gen_vectors.py) from the Noise specification, revision 34. Nothing
# here runs in the build.
#
#   python3 lib/noise/gen_vectors.py /opt/homebrew/lib/libcrypto.dylib
#   clang-format -i lib/noise/test_vectors.h
#
# The first session takes its keys, prologue and payloads from the cacophony
# project's published test vectors ("John Galt"). Its messages are this
# program's, not copied from there.
import os
import random
import sys

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "..", "crypto"))
sys.dont_write_bytecode = True
from gen_vectors import Ssl, hkdf, cstr  # noqa: E402
import hashlib  # noqa: E402

NAME = b"Noise_IK_25519_ChaChaPoly_SHA256"


def sha(data):
    return hashlib.sha256(data).digest()


class Symmetric:
    def __init__(self, ssl):
        self.ssl = ssl
        self.h = self.ck = NAME
        self.k = None
        self.n = 0

    def mix_hash(self, data):
        self.h = sha(self.h + data)

    def mix_key(self, ikm):
        out = hkdf(self.ck, ikm, b"", 64)
        self.ck, self.k, self.n = out[:32], out[32:], 0

    def nonce(self):
        self.n += 1
        return bytes(4) + (self.n - 1).to_bytes(8, "little")

    def encrypt(self, plain):
        out = self.ssl.seal(self.k, self.nonce(), self.h, plain)
        self.mix_hash(out)
        return out


def session(ssl, prologue, init_s, init_e, resp_s, resp_e, payloads):
    """Both handshake messages, the hash and the transport messages, which go in
    turn from the initiator and the responder."""
    s = Symmetric(ssl)
    s.mix_hash(prologue)
    rs = ssl.public(resp_s)
    s.mix_hash(rs)
    messages = []

    e = ssl.public(init_e)
    s.mix_hash(e)
    s.mix_key(ssl.dh(init_e, rs))
    static = s.encrypt(ssl.public(init_s))
    s.mix_key(ssl.dh(init_s, rs))
    messages.append(e + static + s.encrypt(payloads[0]))

    e2 = ssl.public(resp_e)
    s.mix_hash(e2)
    s.mix_key(ssl.dh(resp_e, e))
    s.mix_key(ssl.dh(resp_e, ssl.public(init_s)))
    messages.append(e2 + s.encrypt(payloads[1]))

    out = hkdf(s.ck, b"", b"", 64)
    keys = out[:32], out[32:]
    counts = [0, 0]
    for i, payload in enumerate(payloads[2:]):
        way = i % 2
        nonce = bytes(4) + counts[way].to_bytes(8, "little")
        counts[way] += 1
        messages.append(ssl.seal(keys[way], nonce, b"", payload))
    return s.h, messages


def main():
    ssl = Ssl(sys.argv[1])
    rng = random.Random(0x4e4f4953)
    cases = [(
        b"John Galt",
        bytes.fromhex("e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1"),
        bytes.fromhex("893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a"),
        bytes.fromhex("4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893"),
        bytes.fromhex("bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b"),
        [b"Ludwig von Mises", b"Murray Rothbard", b"F. A. Hayek", b"Carl Menger",
         b"Jean-Baptiste Say", "Eugen B\u00f6hm von Bawerk".encode()],
    )]
    # As M05-1 uses it: its prologue, and nothing in the handshake messages.
    for _ in range(4):
        cases.append((b"vectra gate 1", *[rng.randbytes(32) for _ in range(4)],
                      [b"", b""] + [rng.randbytes(rng.randrange(1, 80)) for _ in range(4)]))
    cases.append((b"", *[rng.randbytes(32) for _ in range(4)],
                  [rng.randbytes(100), rng.randbytes(33), b"", b"x"]))

    out = ["// SPDX-License-Identifier: BSD-2-Clause",
           "// Written by gen_vectors.py from %s and Python's hashlib. Hex strings." % ssl.version(),
           "#pragma once\n",
           "#define SESSION_MESSAGES 6\n",
           "static const struct session {",
           "    const char *prologue, *init_static, *init_ephemeral, *resp_static, *resp_ephemeral;",
           "    const char *hash;",
           "    unsigned messages;",
           "    const char *payload[SESSION_MESSAGES], *message[SESSION_MESSAGES];",
           "} sessions[] = {"]
    for prologue, a, b, c, d, payloads in cases:
        h, messages = session(ssl, prologue, a, b, c, d, payloads)
        out.append("    {%s, %d, {%s}, {%s}}," % (
            ", ".join(cstr(x) for x in (prologue, a, b, c, d, h)), len(payloads),
            ", ".join(cstr(x) for x in payloads), ", ".join(cstr(x) for x in messages)))
    out.append("};\n")
    with open(os.path.join(here, "test_vectors.h"), "w") as f:
        f.write("\n".join(out))


if __name__ == "__main__":
    main()
