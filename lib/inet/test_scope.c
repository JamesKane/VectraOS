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
    inet_scope_permits(word, (const char *const[]){__VA_ARGS__, nullptr}, what, "tcp",             \
                       &(struct inet_addr){{[10] = 0xff, [11] = 0xff, [12] = 10, [15] = 1}}, port)
static bool allows6(const char *proto, const char *text, uint16_t port, const char *pattern)
{
    struct inet_addr six;
    CHECK(inet_addr_parse(text, strlen(text), &six));
    const char *const words[] = {"dial", pattern, nullptr};
    return inet_scope_permits(word, words, INET_SCOPE_DIAL, proto, &six, port);
}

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
    CHECK(!ALLOWS(INET_SCOPE_ADMIN, 0, "dial", "inspect", "listen"));
    CHECK(ALLOWS(INET_SCOPE_ADMIN, 0, "admin"));
    // IPv6 by its canonical text, and the protocol by its name.
    CHECK(allows6("tcp", "FEC0:0::2", 80, "tcp!fec0::2!80"));
    CHECK(allows6("udp", "fec0::2", 53, "udp!fec0::*!53"));
    CHECK(!allows6("tcp", "fec0::2", 53, "udp!*!53"));
    CHECK(!allows6("tcp", "fec1::2", 80, "tcp!fec0::*!*"));
    return TEST_RESULT();
}
