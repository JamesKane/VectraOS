// SPDX-License-Identifier: BSD-2-Clause
#include <pushwire/pushwire.h>
#include <rt/test.h>
#include <string.h>

static void names(void)
{
    CHECK(push_kind_of("bin/hello") == PUSH_BIN);
    CHECK(push_kind_of("lib/libx.so") == PUSH_LIB);
    CHECK(push_kind_of("manifests/hello") == PUSH_MANIFEST);
    CHECK(push_kind_of("warm/kernel") == PUSH_KERNEL);
    CHECK(push_kind_of("bin/") == PUSH_BAD);
    CHECK(push_kind_of("bin/../x") == PUSH_BAD);
    CHECK(push_kind_of("bin/a/b") == PUSH_BAD);
    CHECK(push_kind_of("bin/.x") == PUSH_BAD);
    CHECK(push_kind_of("warm/other") == PUSH_BAD);
    CHECK(push_kind_of("vectra/node/key.0") == PUSH_BAD);
    CHECK(push_kind_of("bin/abcdefghijklmnopqrstuvwxy") == PUSH_BAD);
}

static void items(void)
{
    struct push_item it = {.name = "bin/x", .size = 1234};
    for (unsigned i = 0; i < 32; i++)
        it.sha256[i] = (uint8_t)(i * 7);
    char word[128];
    size_t n = push_item_format(&it, word, sizeof word);
    CHECK(n);
    struct push_item back;
    CHECK(push_item_parse(word, &back));
    CHECK(back.size == 1234 && !memcmp(back.sha256, it.sha256, 32) && !strcmp(back.name, "bin/x"));
    CHECK(!push_item_format(&it, word, 20));
    word[n - 1] = '\0';
    CHECK(!push_item_parse(word, &back));
    CHECK(!push_item_parse("bin/x:0:", &back));
    CHECK(!push_item_parse("bin/x", &back));
    CHECK(!push_item_parse("bin/x:99999999999999999999:00", &back));
}

static void stamps(void)
{
    static const char desc[] = "arm64\0debug\0clang 23\0"
                               "0123456789abcdef";
    uint8_t image[256] = {};
    uint8_t *p = image + 32;
    p[0] = 9;
    p[4] = sizeof desc;
    p[8] = 1;
    memcpy(p + 12, "VectraOS", 9);
    memcpy(p + 24, desc, sizeof desc);
    char got[17];
    CHECK(push_stamp_find(image, sizeof image, got) && !strcmp(got, "0123456789abcdef"));
    CHECK(!push_stamp_find(image, 60, got)); // cut
    p[8] = 2;                                // another kind of note
    CHECK(!push_stamp_find(image, sizeof image, got));
}

int main(void)
{
    names();
    items();
    stamps();
    return TEST_RESULT();
}
