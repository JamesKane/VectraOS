// SPDX-License-Identifier: BSD-2-Clause
#include <bootimg/bootimg.h>
#include <rt/string.h>
#include <rt/test.h>
#include <stdlib.h>

int main(void)
{
    const struct bootimg_file files[] = {
        {"userboot", "code", 5},
        {"a/longer/name", "", 0},
        {"data", "xyz", 3},
    };
    size_t n = bootimg_write(nullptr, 0, files, 3);
    CHECK(n > 4096);
    uint8_t *image = malloc(n);
    CHECK(bootimg_write(image, n - 1, files, 3) == 0);
    CHECK(bootimg_write(image, n, files, 3) == n);

    struct bootimg_entry e;
    CHECK(bootimg_find(image, n, "userboot", &e) && e.size == 5 && !memcmp(e.data, "code", 5));
    CHECK((e.data - image) % 4096 == 0);
    CHECK(bootimg_find(image, n, "data", &e) && e.size == 3);
    CHECK(bootimg_find(image, n, "a/longer/name", &e) && e.size == 0);
    CHECK(!bootimg_find(image, n, "user", &e));
    CHECK(!bootimg_entry(image, n, 3, &e));
    CHECK(!bootimg_entry(image, n - 1, 0, &e));

    // Damage stays inside the buffer (the sanitizer watches).
    uint8_t *copy = malloc(n);
    srand(1);
    for (int round = 0; round < 20000; round++) {
        memcpy(copy, image, n);
        for (int k = 0; k < 3; k++)
            copy[rand() % 96] = (uint8_t)rand();
        for (uint32_t i = 0; i < 8 && bootimg_entry(copy, n, i, &e); i++)
            CHECK(e.data >= copy && e.data + e.size <= copy + n);
    }

    const struct bootimg_file bad = {"", "x", 1};
    CHECK(bootimg_write(nullptr, 0, &bad, 1) == 0);
    free(copy);
    free(image);
    return TEST_RESULT();
}
