// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <rt/test.h>
#include <sha256/sha256.h>

static void expect(const char *text, size_t repeat, const char *hex)
{
    struct sha256 s;
    uint8_t out[32];
    char got[65];
    sha256_init(&s);
    for (size_t i = 0; i < repeat; i++)
        sha256_update(&s, text, strlen(text));
    sha256_final(&s, out);
    for (int i = 0; i < 32; i++)
        snprintf(got + 2 * i, 3, "%02x", out[i]);
    CHECK(!strcmp(got, hex));
}

int main(void)
{
    expect("", 1, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    expect("abc", 1, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    expect("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", 1,
           "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
    expect("a", 1000000, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
    return TEST_RESULT();
}
