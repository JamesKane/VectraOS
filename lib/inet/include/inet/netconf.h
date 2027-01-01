// SPDX-License-Identifier: BSD-2-Clause
// The interface's settings (services §3.1): the node file `net` (M05-1 §3.4) is
// these lines, and each is also a write to ipifc/N/ctl. One authority for the
// IPv4 address: `dhcp` or `static`, and choosing one stops the other. IPv6
// autoconfiguration always runs, and `static6` adds to it. No I/O.
//
//   dhcp                          the IPv4 address from DHCP (the default)
//   static A.B.C.D/N [gateway]    the IPv4 address by hand
//   static6 ADDR/N [gateway]      an IPv6 address, and a gateway, by hand
//   slaac                         takes static6 away
//   dns ADDR                      a DNS server, before what DHCP or a router say
//   nodns                         forgets the dns lines
#pragma once
#include <inet/addr.h>

#define NETCONF_DNS 3

struct netconf {
    bool fixed; // IPv4 by hand
    uint32_t address, gateway;
    unsigned prefix;
    struct inet_addr address6, gateway6; // all zero: none
    unsigned prefix6;
    struct inet_addr dns[NETCONF_DNS];
    unsigned dns_count;
};

enum netconf_change {
    NETCONF_BAD,  // not understood: nothing changed
    NETCONF_NONE, // a blank line or a comment
    NETCONF_IPV4,
    NETCONF_IPV6,
    NETCONF_DNS_CHANGED,
};

// One line, with or without its newline.
enum netconf_change netconf_line(struct netconf *c, const char *line, size_t length);
