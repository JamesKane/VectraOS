// SPDX-License-Identifier: BSD-2-Clause
// The RFCs' vectors, then what a second implementation gives (test_vectors.h).
#include <rt/test.h>
#include <string.h>
#include <crypto/crypto.h>
#include "test_vectors.h"

#define COUNT(a) (sizeof(a) / sizeof *(a))
#define BIG 1024

static int nibble(char c)
{
    return c <= '9' ? c - '0' : (c | 32) - 'a' + 10;
}

// Returns the number of bytes. out must hold them.
static size_t hex(uint8_t *out, const char *s)
{
    size_t n = 0;
    for (; s[0] && s[1]; s += 2)
        out[n++] = (uint8_t)(nibble(s[0]) << 4 | nibble(s[1]));
    return n;
}

static bool is(const uint8_t *bytes, const char *expected)
{
    uint8_t e[BIG];
    size_t n = hex(e, expected);
    return !memcmp(bytes, e, n);
}

// RFC 7748 §5.2 and §6.1.
static void test_x25519_rfc(void)
{
    uint8_t k[32], u[32], out[32];
    hex(k, "a546e36bf0527c9d3b16154b82465edd62144c0ac1fc5a18506a2244ba449ac4");
    hex(u, "e6db6867583030db3594c1a424b15f7c726624ec26b3353b10a903a6d0ab1c4c");
    CHECK(crypto_x25519(out, k, u));
    CHECK(is(out, "c3da55379de9c6908e94ea4df28d084f32eccf03491c71f754b4075577a28552"));
    hex(k, "4b66e9d4d1b4673c5ad22691957d6af5c11b6421e0ea01d42ca4169e7918ba0d");
    hex(u, "e5210f12786811d3f4b7959d0538ae2c31dbe7106fc03c3efc4cd549c715a493");
    CHECK(crypto_x25519(out, k, u));
    CHECK(is(out, "95cbde9476e8907d7aade45cb4b873f88b595a68799fa152e6f8f7647aac7957"));

    memset(k, 0, 32);
    k[0] = 9;
    memcpy(u, k, 32);
    for (int i = 1; i <= 1000; i++) {
        CHECK(crypto_x25519(out, k, u));
        memcpy(u, k, 32);
        memcpy(k, out, 32);
        if (i == 1)
            CHECK(is(k, "422c8e7a6227d7bca1350b3e2bb7279f7897b87bb6854b783c60e80311ae3079"));
    }
    CHECK(is(k, "684cf59ba83309552800ef566f2f4d3c1c3887c49360e3875f2eb94d99532c51"));

    uint8_t a[32], b[32], pa[32], pb[32], s[32];
    hex(a, "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a");
    hex(b, "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb");
    crypto_x25519_public(pa, a);
    crypto_x25519_public(pb, b);
    CHECK(is(pa, "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a"));
    CHECK(is(pb, "de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f"));
    CHECK(crypto_x25519(s, a, pb));
    CHECK(is(s, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"));
    CHECK(crypto_x25519(s, b, pa));
    CHECK(is(s, "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"));
}

static void test_x25519_vectors(void)
{
    for (size_t i = 0; i < COUNT(x25519_vectors); i++) {
        uint8_t key[32], peer[32], out[32];
        hex(key, x25519_vectors[i].key);
        hex(peer, x25519_vectors[i].peer);
        crypto_x25519_public(out, key);
        CHECK(is(out, x25519_vectors[i].public_key));
        CHECK(crypto_x25519(out, key, peer));
        CHECK(is(out, x25519_vectors[i].shared));
    }
    for (size_t i = 0; i < COUNT(low_order_vectors); i++) {
        uint8_t key[32], point[32], out[32], zero[32] = {};
        memset(key, (int)i + 1, 32);
        hex(point, low_order_vectors[i].point);
        memset(out, 0xaa, 32);
        CHECK(!crypto_x25519(out, key, point));
        CHECK(!memcmp(out, zero, 32));
    }
}

// RFC 8439 §2.3.2, §2.4.2, §2.5.2 and §2.8.2.
static void test_chacha_rfc(void)
{
    uint8_t key[32], nonce[12], out[BIG], zero[64] = {};
    for (int i = 0; i < 32; i++)
        key[i] = (uint8_t)i;
    hex(nonce, "000000090000004a00000000");
    crypto_chacha20(out, zero, 64, key, 1, nonce);
    CHECK(is(out, "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e"
                  "d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e"));

    static const char text[] = "Ladies and Gentlemen of the class of '99: If I could offer you "
                               "only one tip for the future, sunscreen would be it.";
    size_t n = sizeof text - 1;
    CHECK(n == 114);
    hex(nonce, "000000000000004a00000000");
    crypto_chacha20(out, (const uint8_t *)text, n, key, 1, nonce);
    CHECK(is(out, "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0b"
                  "f91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d8"
                  "07ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab7793736"
                  "5af90bbf74a35be6b40b8eedf2785e42874d"));

    uint8_t tag[16];
    hex(key, "85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b");
    static const char forum[] = "Cryptographic Forum Research Group";
    crypto_poly1305(tag, key, forum, sizeof forum - 1);
    CHECK(is(tag, "a8061dc1305136c6c22b8baf0c0127a9"));

    uint8_t ad[12], sealed[BIG], opened[BIG];
    for (int i = 0; i < 32; i++)
        key[i] = (uint8_t)(0x80 + i);
    hex(nonce, "070000004041424344454647");
    hex(ad, "50515253c0c1c2c3c4c5c6c7");
    crypto_aead_seal(sealed, key, nonce, ad, sizeof ad, (const uint8_t *)text, n);
    CHECK(is(sealed, "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6"
                     "3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36"
                     "92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc"
                     "3ff4def08e4b7a9de576d26586cec64b6116"));
    CHECK(is(sealed + n, "1ae10b594f09e26a7e902ecbd0600691"));
    CHECK(crypto_aead_open(opened, key, nonce, ad, sizeof ad, sealed, n + 16));
    CHECK(!memcmp(opened, text, n));

    // Every byte of the tag, the text, the nonce and the data counts.
    for (size_t i = 0; i < n + 16; i++) {
        sealed[i] ^= 1;
        memset(opened, 0x5a, n);
        CHECK(!crypto_aead_open(opened, key, nonce, ad, sizeof ad, sealed, n + 16));
        CHECK(opened[0] == 0x5a && opened[n - 1] == 0x5a);
        sealed[i] ^= 1;
    }
    for (size_t i = 0; i < sizeof ad; i++) {
        ad[i] ^= 0x80;
        CHECK(!crypto_aead_open(opened, key, nonce, ad, sizeof ad, sealed, n + 16));
        ad[i] ^= 0x80;
    }
    nonce[11] ^= 1;
    CHECK(!crypto_aead_open(opened, key, nonce, ad, sizeof ad, sealed, n + 16));
    nonce[11] ^= 1;
    for (size_t length = 0; length < n + 16; length++)
        CHECK(!crypto_aead_open(opened, key, nonce, ad, sizeof ad, sealed, length));
}

static void test_chacha_vectors(void)
{
    uint8_t key[32], nonce[12], ad[BIG], in[BIG], out[BIG], tag[16];
    for (size_t i = 0; i < COUNT(aead_vectors); i++) {
        hex(key, aead_vectors[i].key);
        hex(nonce, aead_vectors[i].nonce);
        size_t a = hex(ad, aead_vectors[i].ad), n = hex(in, aead_vectors[i].plain);
        crypto_aead_seal(out, key, nonce, ad, a, in, n);
        CHECK(is(out, aead_vectors[i].sealed));
        // In place, both ways.
        crypto_aead_seal(in, key, nonce, ad, a, in, n);
        CHECK(!memcmp(in, out, n + 16));
        CHECK(crypto_aead_open(in, key, nonce, ad, a, in, n + 16));
        CHECK(is(in, aead_vectors[i].plain));
    }
    for (size_t i = 0; i < COUNT(chacha_vectors); i++) {
        uint8_t c[4];
        hex(key, chacha_vectors[i].key);
        hex(nonce, chacha_vectors[i].nonce);
        hex(c, chacha_vectors[i].counter);
        uint32_t counter =
            (uint32_t)c[0] << 24 | (uint32_t)c[1] << 16 | (uint32_t)c[2] << 8 | c[3];
        size_t n = hex(in, chacha_vectors[i].plain);
        crypto_chacha20(out, in, n, key, counter, nonce);
        CHECK(is(out, chacha_vectors[i].cipher));
    }
    for (size_t i = 0; i < COUNT(poly1305_vectors); i++) {
        hex(key, poly1305_vectors[i].key);
        size_t n = hex(in, poly1305_vectors[i].message);
        crypto_poly1305(tag, key, in, n);
        CHECK(is(tag, poly1305_vectors[i].tag));
    }
}

static void test_hmac_hkdf(void)
{
    uint8_t key[BIG], data[BIG], out[BIG], prk[32], salt[BIG], info[BIG];
    struct crypto_hmac h;

    // RFC 4231, test cases 1 and 2.
    memset(key, 0x0b, 20);
    crypto_hmac_init(&h, key, 20);
    crypto_hmac_update(&h, "Hi There", 8);
    crypto_hmac_final(&h, out);
    CHECK(is(out, "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"));
    crypto_hmac_init(&h, "Jefe", 4);
    crypto_hmac_update(&h, "what do ya want ", 16);
    crypto_hmac_update(&h, "for nothing?", 12);
    crypto_hmac_final(&h, out);
    CHECK(is(out, "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"));

    // RFC 5869, A.1 to A.3.
    memset(key, 0x0b, 22);
    for (int i = 0; i < 13; i++)
        salt[i] = (uint8_t)i;
    for (int i = 0; i < 10; i++)
        info[i] = (uint8_t)(0xf0 + i);
    crypto_hkdf_extract(prk, salt, 13, key, 22);
    CHECK(is(prk, "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5"));
    CHECK(crypto_hkdf_expand(out, 42, prk, info, 10));
    CHECK(is(out, "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf"
                  "34007208d5b887185865"));

    for (int i = 0; i < 80; i++) {
        key[i] = (uint8_t)i;
        salt[i] = (uint8_t)(0x60 + i);
        info[i] = (uint8_t)(0xb0 + i);
    }
    crypto_hkdf_extract(prk, salt, 80, key, 80);
    CHECK(is(prk, "06a6b88c5853361a06104c9ceb35b45cef760014904671014a193f40c15fc244"));
    CHECK(crypto_hkdf_expand(out, 82, prk, info, 80));
    CHECK(is(out, "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c"
                  "59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71"
                  "cc30c58179ec3e87c14c01d5c1f3434f1d87"));

    memset(key, 0x0b, 22);
    crypto_hkdf_extract(prk, nullptr, 0, key, 22);
    CHECK(is(prk, "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04"));
    CHECK(crypto_hkdf_expand(out, 42, prk, nullptr, 0));
    CHECK(is(out, "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d"
                  "9d201395faa4b61a96c8"));
    static uint8_t much[255 * 32 + 1];
    CHECK(crypto_hkdf_expand(much, 255 * 32, prk, nullptr, 0));
    CHECK(!crypto_hkdf_expand(much, sizeof much, prk, nullptr, 0));

    for (size_t i = 0; i < COUNT(hmac_vectors); i++) {
        size_t k = hex(key, hmac_vectors[i].key), n = hex(data, hmac_vectors[i].data);
        crypto_hmac_init(&h, key, k);
        crypto_hmac_update(&h, data, n);
        crypto_hmac_final(&h, out);
        CHECK(is(out, hmac_vectors[i].mac));
    }
    for (size_t i = 0; i < COUNT(hkdf_vectors); i++) {
        size_t s = hex(salt, hkdf_vectors[i].salt), k = hex(key, hkdf_vectors[i].ikm);
        size_t f = hex(info, hkdf_vectors[i].info), n = strlen(hkdf_vectors[i].okm) / 2;
        crypto_hkdf_extract(prk, salt, s, key, k);
        CHECK(crypto_hkdf_expand(out, n, prk, info, f));
        CHECK(is(out, hkdf_vectors[i].okm));
    }
}

static void test_equal(void)
{
    uint8_t a[40] = {}, b[40] = {};
    CHECK(crypto_equal(a, b, sizeof a));
    CHECK(crypto_equal(a, b, 0));
    for (size_t i = 0; i < sizeof a; i++) {
        for (int bit = 0; bit < 8; bit++) {
            b[i] = (uint8_t)(1 << bit);
            CHECK(!crypto_equal(a, b, sizeof a));
            b[i] = 0;
        }
    }
    memset(a, 0xff, sizeof a);
    crypto_wipe(a, sizeof a);
    CHECK(crypto_equal(a, b, sizeof a));
}

int main(void)
{
    test_x25519_rfc();
    test_x25519_vectors();
    test_chacha_rfc();
    test_chacha_vectors();
    test_hmac_hkdf();
    test_equal();
    return TEST_RESULT();
}
