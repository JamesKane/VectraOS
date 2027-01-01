// SPDX-License-Identifier: BSD-2-Clause
#include <inet/netconf.h>

// The next word of [*s, end); false at the end or at a comment.
static bool word(const char **s, const char *end, const char **w, size_t *n)
{
    const char *p = *s;
    while (p < end && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n'))
        p++;
    if (p == end || *p == '#')
        return false;
    *w = p;
    while (p < end && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n')
        p++;
    *n = (size_t)(p - *w);
    *s = p;
    return true;
}

static bool is(const char *w, size_t n, const char *name)
{
    return strlen(name) == n && !memcmp(w, name, n);
}

// "address/prefix", of the family asked for.
static bool prefixed(const char *w, size_t n, bool v4, struct inet_addr *address, unsigned *prefix)
{
    size_t slash = 0;
    while (slash < n && w[slash] != '/')
        slash++;
    if (slash + 1 >= n || n - slash > 4 || !inet_addr_parse(w, slash, address) ||
        inet_addr_is_v4(address) != v4)
        return false;
    unsigned v = 0;
    for (size_t i = slash + 1; i < n; i++) {
        if (w[i] < '0' || w[i] > '9')
            return false;
        v = v * 10 + (unsigned)(w[i] - '0');
    }
    *prefix = v;
    return v >= 1 && v <= (v4 ? 32u : 128u);
}

// An address one machine can have.
static bool host(const struct inet_addr *a)
{
    const struct inet_addr zero4 = inet_v4(0), all = inet_v4(UINT32_MAX);
    return !inet_addr_any(a) && !inet_addr_multicast(a) && !inet_addr_loopback(a) &&
           !inet_addr_eq(a, &zero4) && !inet_addr_eq(a, &all);
}

enum netconf_change netconf_line(struct netconf *c, const char *line, size_t length)
{
    const char *s = line, *end = line + length, *w[4];
    size_t n[4];
    unsigned count = 0;
    while (count < 4 && word(&s, end, &w[count], &n[count]))
        count++;
    if (!count)
        return NETCONF_NONE;
    if (count == 1 && is(w[0], n[0], "dhcp")) {
        c->fixed = false;
        c->address = c->gateway = c->prefix = 0;
        return NETCONF_IPV4;
    }
    if (count == 1 && is(w[0], n[0], "slaac")) {
        c->address6 = c->gateway6 = (struct inet_addr){};
        c->prefix6 = 0;
        return NETCONF_IPV6;
    }
    if (count == 1 && is(w[0], n[0], "nodns")) {
        c->dns_count = 0;
        return NETCONF_DNS_CHANGED;
    }
    if (count == 2 && is(w[0], n[0], "dns")) {
        struct inet_addr a;
        if (!inet_addr_parse(w[1], n[1], &a) || inet_addr_any(&a) || inet_addr_multicast(&a) ||
            c->dns_count == NETCONF_DNS)
            return NETCONF_BAD;
        c->dns[c->dns_count++] = a;
        return NETCONF_DNS_CHANGED;
    }
    bool v4 = is(w[0], n[0], "static");
    if ((count != 2 && count != 3) || (!v4 && !is(w[0], n[0], "static6")))
        return NETCONF_BAD;
    struct inet_addr address, gateway = {};
    unsigned prefix;
    if (!prefixed(w[1], n[1], v4, &address, &prefix) || !host(&address))
        return NETCONF_BAD;
    if (count == 3 && (!inet_addr_parse(w[2], n[2], &gateway) || inet_addr_is_v4(&gateway) != v4 ||
                       !host(&gateway)))
        return NETCONF_BAD;
    if (v4) {
        c->fixed = true;
        c->address = inet_addr_v4(&address);
        c->prefix = prefix;
        c->gateway = count == 3 ? inet_addr_v4(&gateway) : 0;
        return NETCONF_IPV4;
    }
    if (inet_addr_linklocal(&address)) // that one is the card's
        return NETCONF_BAD;
    c->address6 = address;
    c->prefix6 = prefix;
    c->gateway6 = gateway;
    return NETCONF_IPV6;
}
