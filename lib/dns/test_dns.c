// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <dns/dns.h>

#define S UINT64_C(1000000000)

static uint8_t msg[1500];
static size_t at;

static void u16(unsigned v)
{
    msg[at++] = (uint8_t)(v >> 8), msg[at++] = (uint8_t)v;
}

static void u32(uint32_t v)
{
    u16(v >> 16), u16(v & 0xffff);
}

static void labels(const char *name)
{
    while (*name) {
        size_t n = strcspn(name, ".");
        msg[at++] = (uint8_t)n;
        memcpy(msg + at, name, n);
        at += n;
        name += n + (name[n] == '.');
    }
    msg[at++] = 0;
}

// A reply to (id 7, name, type) with this many answers and authorities.
static void header(const char *name, uint16_t type, unsigned flags, unsigned an, unsigned ns)
{
    at = 0;
    u16(7), u16(0x8180 | flags), u16(1), u16(an), u16(ns), u16(0);
    labels(name);
    u16(type), u16(1);
}

static void record(const char *owner, uint16_t type, uint32_t ttl, const void *data, size_t size)
{
    if (owner)
        labels(owner);
    else
        u16(0xc00c); // the question's
    u16(type), u16(1), u32(ttl), u16((unsigned)size);
    memcpy(msg + at, data, size);
    at += size;
}

static void named(const char *owner, uint16_t type, uint32_t ttl, const char *target)
{
    labels(owner);
    u16(type), u16(1), u32(ttl);
    size_t length = at;
    u16(0);
    labels(target);
    msg[length + 1] = (uint8_t)(at - length - 2);
}

static struct dns_answer a;

static enum dns_result reply(const char *name, uint16_t type)
{
    return dns_reply(msg, at, 7, name, type, &a);
}

static void test_query(void)
{
    uint8_t q[DNS_QUERY];
    size_t n = dns_query(q, 0x1234, "example.com", DNS_AAAA);
    CHECK(n == 12 + 13 + 4 + 11 && q[0] == 0x12 && q[1] == 0x34 && q[2] == 1 && q[11] == 1);
    CHECK(!memcmp(q + 12, "\007example\003com\0", 13) && q[12 + 14] == 28);
    CHECK(!dns_query(q, 1, "a..b", DNS_A));
    char name[DNS_NAME];
    CHECK(dns_name("ExAmple.COM.", 12, name) && !strcmp(name, "example.com"));
    CHECK(!dns_name("", 0, name) && !dns_name(".", 1, name) && !dns_name("a..b", 4, name));
    CHECK(!dns_name("a b", 3, name) && !dns_name("a\n", 2, name));
    struct inet_addr x;
    CHECK(inet_addr_parse("10.0.2.15", 9, &x));
    dns_reverse(&x, name);
    CHECK(!strcmp(name, "15.2.0.10.in-addr.arpa"));
    CHECK(inet_addr_parse("2001:db8::1", 11, &x));
    dns_reverse(&x, name);
    CHECK(strlen(name) == 72 && !memcmp(name, "1.0.0.0.", 8) &&
          strstr(name, "8.b.d.0.1.0.0.2.ip6"));
}

static const uint8_t four[4] = {192, 0, 2, 1}, other[4] = {192, 0, 2, 66};

static void test_reply(void)
{
    header("www.example.com", DNS_A, 0, 3, 0);
    named("www.example.com", DNS_CNAME, 300, "host.example.net");
    record("host.example.net", DNS_A, 60, four, 4);
    // Not of the chain: never taken (F-services-26).
    record("bank.example.org", DNS_A, 60, other, 4);
    CHECK(reply("www.example.com", DNS_A) == DNS_ANSWER && a.count == 1 && a.ttl == 60);
    CHECK(!strcmp(a.text, "www.example.com cname host.example.net\n"
                          "host.example.net ip 192.0.2.1\n"));
    // Another's id, another's question, a query: not answers.
    CHECK(dns_reply(msg, at, 8, "www.example.com", DNS_A, &a) == DNS_IGNORE);
    CHECK(reply("www.example.org", DNS_A) == DNS_IGNORE);
    CHECK(reply("www.example.com", DNS_AAAA) == DNS_IGNORE);
    msg[2] &= 0x7f;
    CHECK(reply("www.example.com", DNS_A) == DNS_IGNORE);

    header("a.test", DNS_A, 0x200, 0, 0);
    CHECK(reply("a.test", DNS_A) == DNS_TRUNCATED);
    header("a.test", DNS_A, 2, 0, 0); // server failure
    CHECK(reply("a.test", DNS_A) == DNS_REFUSAL);
    // No such name: kept for what the SOA of its zone says.
    static const uint8_t soa[22] = {0, 0, [18] = 0, 0, 0, 120};
    header("no.a.test", DNS_A, 3, 0, 1);
    record("a.test", DNS_SOA, 600, soa, sizeof soa);
    CHECK(reply("no.a.test", DNS_A) == DNS_ANSWER && !a.count && a.rcode == 3 && a.ttl == 120);
    header("no.a.test", DNS_A, 3, 0, 1);
    record("b.test", DNS_SOA, 600, soa, sizeof soa); // not its zone
    CHECK(reply("no.a.test", DNS_A) == DNS_ANSWER && a.ttl == 0);

    // A pointer that does not go back, and one to itself.
    header("a.test", DNS_A, 0, 1, 0);
    u16(0xc000 | (unsigned)at);
    u16(DNS_A), u16(1), u32(1), u16(4), u32(0);
    CHECK(reply("a.test", DNS_A) == DNS_REFUSAL);

    static const uint8_t mx[] = {0, 10, 4, 'm', 'a', 'i', 'l', 0xc0, 0x0c};
    header("a.test", DNS_MX, 0, 1, 0);
    record(nullptr, DNS_MX, 5, mx, sizeof mx);
    CHECK(reply("a.test", DNS_MX) == DNS_ANSWER && !strcmp(a.text, "a.test mx 10 mail.a.test\n"));
    static const uint8_t txt[] = {3, 'a', '\n', 'b', 2, 'c', 'd'};
    header("a.test", DNS_TXT, 0, 1, 0);
    record(nullptr, DNS_TXT, 5, txt, sizeof txt);
    CHECK(reply("a.test", DNS_TXT) == DNS_ANSWER && !strcmp(a.text, "a.test txt a?bcd\n"));
    // More records than fit: whole lines only.
    header("a.test", DNS_A, 0, 60, 0);
    for (int i = 0; i < 60; i++)
        record(nullptr, DNS_A, 5, four, 4);
    CHECK(reply("a.test", DNS_A) == DNS_ANSWER && a.length < DNS_TEXT &&
          a.text[a.length - 1] == '\n');
}

static void test_resolve(void)
{
    static struct dns_resolve r;
    struct inet_addr servers[2] = {inet_v4(1), inet_v4(2)};
    dns_resolve_start(&r, "a.test", DNS_A, servers, 2);
    for (unsigned i = 0; i < 4; i++) {
        const struct inet_addr *s = dns_resolve_next(&r, (uint16_t)(100 + i));
        CHECK(s && inet_addr_eq(s, &servers[i % 2]) && r.id == 100 + i && !r.tcp);
    }
    CHECK(!dns_resolve_next(&r, 1));
    dns_resolve_start(&r, "a.test", DNS_A, servers, 1);
    CHECK(dns_resolve_next(&r, 7));
    header("a.test", DNS_A, 0x200, 0, 0);
    CHECK(dns_resolve_reply(&r, msg, at, &a) == DNS_TRUNCATED && r.tcp);
    CHECK(dns_resolve_reply(&r, msg, at, &a) == DNS_REFUSAL);
    dns_resolve_start(&r, "a.test", DNS_A, servers, 0);
    CHECK(!dns_resolve_next(&r, 1));
}

static void test_cache(void)
{
    static struct dns_cache c;
    struct dns_answer v = {.count = 1, .ttl = 10, .text = "x", .length = 1};
    dns_cache_keep(&c, "a.test", DNS_A, &v, S);
    const struct dns_entry *e = dns_cache_find(&c, "a.test", DNS_A, 10 * S);
    CHECK(e && e->length == 1 && !dns_cache_find(&c, "a.test", DNS_AAAA, S));
    CHECK(!dns_cache_find(&c, "a.test", DNS_A, 11 * S));
    v.ttl = 0;
    dns_cache_keep(&c, "b.test", DNS_A, &v, S);
    CHECK(!dns_cache_find(&c, "b.test", DNS_A, S));
    // Full: the one nearest its end gives way.
    for (unsigned i = 0; i <= DNS_CACHE; i++) {
        char name[32];
        snprintf(name, sizeof name, "n%u.test", i);
        v.ttl = 100 + i;
        dns_cache_keep(&c, name, DNS_A, &v, S);
    }
    CHECK(dns_cache_find(&c, "n512.test", DNS_A, S) && !dns_cache_find(&c, "a.test", DNS_A, S));
    dns_cache_clear(&c);
    CHECK(!dns_cache_find(&c, "n512.test", DNS_A, S));
}

static uint32_t random_state = 5;

static uint32_t draw(uint32_t below)
{
    random_state = random_state * 1103515245 + 12345;
    return (random_state >> 8) % below;
}

// Damaged replies, each in a buffer of its exact size.
static void test_damage(void)
{
    static const uint16_t kinds[] = {DNS_A, DNS_AAAA, DNS_CNAME, DNS_PTR, DNS_MX, DNS_TXT, DNS_SOA};
    static const uint8_t data[24] = {0, 10, 1, 'a', 0xc0, 0x0c, 0, 0, 0, 1, 2, 3, 4, 5};
    for (unsigned i = 0; i < 100000; i++) {
        uint16_t type = kinds[draw(6)];
        unsigned an = draw(4), ns = draw(2);
        header("a.test", type, draw(3) ? 0 : draw(16), an, ns);
        for (unsigned k = 0; k < an + ns; k++)
            record(nullptr, kinds[draw(7)], 5, data, draw(sizeof data + 1));
        for (unsigned k = draw(6); k; k--)
            msg[draw((uint32_t)at)] = (uint8_t)draw(256);
        size_t n = draw(4) ? at : draw((uint32_t)at + 1);
        uint8_t *copy = malloc(n ? n : 1);
        memcpy(copy, msg, n);
        (void)dns_reply(copy, n, 7, "a.test", type, &a);
        CHECK(a.length < DNS_TEXT);
        free(copy);
    }
}

int main(void)
{
    test_query();
    test_reply();
    test_resolve();
    test_cache();
    test_damage();
    return TEST_RESULT();
}
