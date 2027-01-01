// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <ndb/ndb.h>

static struct ndb db;

static unsigned load(const char *text)
{
    size_t n = strlen(text);
    char *scratch = malloc(n + 1);
    unsigned bad = ndb_load(&db, text, n, scratch);
    free(scratch);
    return bad;
}

static struct inet_addr addr(const char *s)
{
    struct inet_addr a = {};
    CHECK(inet_addr_parse(s, strlen(s), &a));
    return a;
}

static bool is(const char *got, const char *want)
{
    return got && !strcmp(got, want);
}

int main(void)
{
    CHECK(!load("# services\n"
                "tcp=http port=80\n"
                "udp=dns port=53\n"
                "tcp=dns port=53\n"
                "sys=nas dom=nas.home\n"
                "\tip=192.168.1.9 ether=001122334455\n"
                "\tipv6=fd00::9\n"
                "ipnet=all ip=0.0.0.0 ipmask=/0 dns=1.1.1.1\n"
                "ipnet=home ip=192.168.1.0 ipmask=/24\n\tdns=192.168.1.1\n"
                "ipnet=six ip=fd00:: ipmask=/64 dns=fd00::1\n"));
    CHECK(cs_port(&db, "tcp", "http") == 80 && cs_port(&db, "udp", "http") == 0);
    CHECK(cs_port(&db, "udp", "dns") == 53 && cs_port(&db, "tcp", "8080") == 8080);
    CHECK(cs_port(&db, "tcp", "65536") == 0 && cs_port(&db, "tcp", "no") == 0);
    struct inet_addr got[4], nine = addr("192.168.1.9"), six = addr("fd00::9");
    CHECK(cs_hosts(&db, "nas", got, 4) == 2 && inet_addr_eq(&got[0], &nine) &&
          inet_addr_eq(&got[1], &six));
    CHECK(cs_hosts(&db, "nas.home", got, 1) == 1 && cs_hosts(&db, "other", got, 4) == 0);
    struct inet_addr home = addr("192.168.1.50"), away = addr("10.0.0.1"), h6 = addr("fd00::50"),
                     a6 = addr("2001:db8::1");
    CHECK(is(ndb_ipnet(&db, &home, "dns"), "192.168.1.1"));
    CHECK(is(ndb_ipnet(&db, &away, "dns"), "1.1.1.1"));
    CHECK(is(ndb_ipnet(&db, &h6, "dns"), "fd00::1") && !ndb_ipnet(&db, &a6, "dns"));
    int e = ndb_search(&db, "sys", "nas", 0);
    CHECK(e >= 0 && is(ndb_value(&db, e, "sys", "nas", "dom"), "nas.home"));
    CHECK(is(ndb_value(&db, e, "ip", nullptr, "ether"), "001122334455"));
    CHECK(ndb_search(&db, "sys", "nas", e + 1) == -1 && !ndb_value(&db, e, nullptr, nullptr, "no"));

    // A second file goes after the first; a bad line is left out alone.
    CHECK(load("sys=pc ip=192.168.1.2\n\tdom='open\n\tip=192.168.1.3\n") == 2);
    CHECK(cs_hosts(&db, "pc", got, 4) == 2);
    ndb_clear(&db);
    CHECK(load("  sys=lost\nsys=found ip=::1\n") == 1 && cs_hosts(&db, "found", got, 4) == 1);

    struct cs_dial d;
    CHECK(cs_parse("net!example.com!http", 20, &d) && !strcmp(d.host, "example.com"));
    CHECK(cs_parse("tcp!fec0::2!80", 14, &d) && !strcmp(d.host, "fec0::2"));
    CHECK(cs_parse("udp!*!53", 8, &d));
    static const char *const bad[] = {"",       "tcp",       "tcp!a",     "tcp!!1",   "tcp!a!",
                                      "il!a!1", "tcp!a!1!2", "tcp!a b!1", "tcp!a\n!1"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++)
        CHECK(!cs_parse(bad[i], strlen(bad[i]), &d));

    // Damage: any bytes, up to the table's bounds.
    static const char alphabet[] = "ipnetsysdom=/:.0123456789' \t\n#!";
    uint32_t r = 3;
    for (unsigned i = 0; i < 3000; i++) {
        r = r * 1103515245 + 12345;
        size_t n = (r >> 8) % (i % 100 ? 300 : 60000);
        char *text = malloc(n ? n : 1), *scratch = malloc(n + 1);
        for (size_t k = 0; k < n; k++) {
            r = r * 1103515245 + 12345;
            text[k] = alphabet[(r >> 8) % (sizeof alphabet - 1)];
        }
        if (i % 7 == 0)
            ndb_clear(&db);
        (void)ndb_load(&db, text, n, scratch);
        CHECK(db.pairs <= NDB_PAIRS && db.used <= NDB_TEXT);
        (void)ndb_ipnet(&db, &home, "dns");
        (void)cs_hosts(&db, "a", got, 4);
        struct cs_dial c;
        (void)cs_parse(text, n, &c);
        free(text);
        free(scratch);
    }
    return TEST_RESULT();
}
