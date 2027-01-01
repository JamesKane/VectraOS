// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <string.h>
#include <inet/scope.h>

static const char *word(const void *ctx, size_t *at)
{
    const char *const *words = ctx;
    return words[*at] ? words[(*at)++] : nullptr;
}

#define ALLOWS(what, port, ...)                                                                    \
    inet_scope_permits(word, (const char *const[]){__VA_ARGS__, nullptr}, what, 0x0a000001, port)

int main(void)
{
    CHECK(ALLOWS(INET_SCOPE_DIAL, 80, "dial"));
    CHECK(ALLOWS(INET_SCOPE_DIAL, 80, "dial", "tcp!10.0.0.*!80"));
    CHECK(!ALLOWS(INET_SCOPE_DIAL, 81, "dial", "tcp!10.0.0.*!80"));
    CHECK(ALLOWS(INET_SCOPE_LISTEN, 7, "dial", "listen", "7"));
    CHECK(!ALLOWS(INET_SCOPE_LISTEN, 8, "dial", "listen", "7"));
    CHECK(ALLOWS(INET_SCOPE_INSPECT, 0, "listen", "7", "inspect"));
    // A pattern is not a word of its own.
    CHECK(!ALLOWS(INET_SCOPE_INSPECT, 0, "dial", "inspect"));
    CHECK(!ALLOWS(INET_SCOPE_INSPECT, 0, "listen", "inspect"));
    CHECK(!ALLOWS(INET_SCOPE_DIAL, 80, "dial", "inspect"));
    return TEST_RESULT();
}
