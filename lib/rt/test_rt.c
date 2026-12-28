// SPDX-License-Identifier: BSD-2-Clause
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <setjmp.h>
#include <rt/format.h>
#include <rt/inttypes.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <rt/test.h>

static char said[256];
static size_t said_length;
static jmp_buf halted;

void panic_write(const char *text, size_t n)
{
    memcpy(said + said_length, text, n);
    said_length += n;
}

void panic_halt(void)
{
    longjmp(halted, 1);
}

static void test_format(void)
{
    char b[128];
    vx_snprintf(b, sizeof b, "%d %d %u %x", 0, INT32_MIN, 42u, 0xbeefu);
    CHECK(!strcmp(b, "0 -2147483648 42 beef"));
    vx_snprintf(b, sizeof b, "%" VX_PRIu64 " %" VX_PRId64, UINT64_MAX, INT64_MIN);
    CHECK(!strcmp(b, "18446744073709551615 -9223372036854775808"));
    vx_snprintf(b, sizeof b, "[%5d][%05d][%zu]", -42, -42, (size_t)7);
    CHECK(!strcmp(b, "[  -42][-0042][7]"));
    vx_snprintf(b, sizeof b, "%c%s%.*s%%", 'a', "bc", 2, "defg");
    CHECK(!strcmp(b, "abcde%"));
    CHECK(vx_snprintf(b, 4, "abcdef") == 6);
    CHECK(!strcmp(b, "abc"));
    CHECK(vx_snprintf(nullptr, 0, "ab") == 2);
}

static void test_memory(void)
{
    char a[8] = "abcdefg";
    vx_memmove(a + 2, a, 4);
    CHECK(!memcmp(a, "ababcdg", 8));
    char b[8] = "abcdefg";
    vx_memmove(b, b + 2, 4);
    CHECK(!memcmp(b, "cdefefg", 8));
    vx_memset(b, 'x', 3);
    CHECK(!memcmp(b, "xxxfefg", 8));
    vx_memcpy(b, "123", 3);
    CHECK(!memcmp(b, "123fefg", 8));
    CHECK(vx_memcmp("a", "b", 1) < 0 && vx_memcmp("b", "a", 1) > 0);
    CHECK(vx_memcmp("\x80", "\x01", 1) > 0);
    CHECK(vx_strlen("four") == 4);
}

static void test_panic(void)
{
    if (!setjmp(halted))
        panic("number %d", 5);
    CHECK(said_length == 16 && !memcmp(said, "panic: number 5\n", 16));
    if (!setjmp(halted))
        panic("again");
    CHECK(said_length == 16); // a second panic goes straight to halt
}

int main(void)
{
    test_format();
    test_memory();
    test_panic();
    return TEST_RESULT();
}
