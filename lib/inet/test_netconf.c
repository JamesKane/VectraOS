// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>
#include <inet/netconf.h>

static enum netconf_change line(struct netconf *c, const char *s)
{
    return netconf_line(c, s, strlen(s));
}

int main(void)
{
    struct netconf c = {};
    CHECK(line(&c, "") == NETCONF_NONE && line(&c, "  # dhcp\n") == NETCONF_NONE);
    CHECK(line(&c, "static 192.168.1.5/24 192.168.1.1\n") == NETCONF_IPV4);
    CHECK(c.fixed && c.address == 0xc0a80105 && c.gateway == 0xc0a80101 && c.prefix == 24);
    CHECK(line(&c, "dhcp") == NETCONF_IPV4 && !c.fixed && !c.address);
    CHECK(line(&c, "static6 fd00::15/64") == NETCONF_IPV6 && c.prefix6 == 64 &&
          inet_addr_any(&c.gateway6));
    CHECK(line(&c, "static6 2001:db8::15/64 fe80::1 # router") == NETCONF_IPV6 &&
          !inet_addr_any(&c.gateway6));
    CHECK(line(&c, "slaac") == NETCONF_IPV6 && inet_addr_any(&c.address6));
    CHECK(line(&c, "dns 10.0.2.3") == NETCONF_DNS_CHANGED &&
          line(&c, "dns ::1") == NETCONF_DNS_CHANGED && c.dns_count == 2);
    CHECK(line(&c, "dns 1.1.1.1") == NETCONF_DNS_CHANGED && line(&c, "dns 8.8.8.8") == NETCONF_BAD);
    CHECK(line(&c, "nodns") == NETCONF_DNS_CHANGED && !c.dns_count);
    static const char *const bad[] = {"static",
                                      "static 10.0.0.1",
                                      "static 10.0.0.1/0",
                                      "static 10.0.0.1/33",
                                      "static ::1/64",
                                      "static6 10.0.0.1/24",
                                      "static6 fe80::1/64",
                                      "static6 ff02::1/64",
                                      "static 0.0.0.0/8",
                                      "static 10.0.0.1/24 x",
                                      "dhcp now",
                                      "dns",
                                      "dns host",
                                      "static 10.0.0.1/24 10.0.0.2 more"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        struct netconf was = c;
        CHECK(line(&c, bad[i]) == NETCONF_BAD && !memcmp(&was, &c, sizeof c));
    }
    // Damage: any bytes, read no further than their length.
    static const char alphabet[] = "dhcpstai6ns /.:0123456789#\n";
    uint32_t r = 1;
    for (unsigned i = 0; i < 100000; i++) {
        r = r * 1103515245 + 12345;
        size_t n = (r >> 8) % 40;
        char *s = malloc(n ? n : 1);
        for (size_t k = 0; k < n; k++) {
            r = r * 1103515245 + 12345;
            s[k] = alphabet[(r >> 8) % (sizeof alphabet - 1)];
        }
        if (n > 7 && r & 1)
            memcpy(s, "static ", 7);
        (void)netconf_line(&c, s, n);
        free(s);
    }
    return TEST_RESULT();
}
