// SPDX-License-Identifier: BSD-2-Clause
#include <dns/dns.h>
#include <rt/string.h>

#define SECOND UINT64_C(1000000000)
#define NEGATIVE_MOST 900u // RFC 2308 §5 allows hours; a home's names change

void dns_resolve_start(struct dns_resolve *r, const char *name, uint16_t type,
                       const struct inet_addr *server, unsigned servers)
{
    *r = (struct dns_resolve){.type = type};
    size_t n = strlen(name);
    memcpy(r->name, name, n < DNS_NAME ? n : DNS_NAME - 1);
    r->servers = servers < DNS_SERVERS ? servers : DNS_SERVERS;
    memcpy(r->server, server, r->servers * sizeof *server);
}

const struct inet_addr *dns_resolve_next(struct dns_resolve *r, uint16_t random)
{
    if (r->turn >= 2 * r->servers)
        return nullptr;
    r->id = random;
    r->tcp = false;
    return &r->server[r->turn++ % r->servers];
}

enum dns_result dns_resolve_reply(struct dns_resolve *r, const uint8_t *message, size_t length,
                                  struct dns_answer *out)
{
    enum dns_result result = dns_reply(message, length, r->id, r->name, r->type, out);
    if (result == DNS_TRUNCATED) {
        if (r->tcp) // over TCP nothing is
            return DNS_REFUSAL;
        r->tcp = true;
    }
    return result;
}

const struct dns_entry *dns_cache_find(const struct dns_cache *c, const char *name, uint16_t type,
                                       uint64_t now)
{
    for (unsigned i = 0; i < DNS_CACHE; i++) {
        const struct dns_entry *e = &c->entry[i];
        if (e->until > now && e->type == type && !strcmp(e->name, name))
            return e;
    }
    return nullptr;
}

void dns_cache_keep(struct dns_cache *c, const char *name, uint16_t type,
                    const struct dns_answer *a, uint64_t now)
{
    uint32_t ttl = a->ttl > DNS_TTL_MOST ? DNS_TTL_MOST : a->ttl;
    if (!a->count && ttl > NEGATIVE_MOST)
        ttl = NEGATIVE_MOST;
    size_t n = strlen(name);
    if (!ttl || n >= DNS_NAME)
        return;
    struct dns_entry *e = &c->entry[0];
    for (unsigned i = 0; i < DNS_CACHE; i++) {
        struct dns_entry *k = &c->entry[i];
        if (k->until && k->type == type && !strcmp(k->name, name)) {
            e = k;
            break;
        }
        if (k->until < e->until)
            e = k;
    }
    memcpy(e->name, name, n + 1);
    e->type = type;
    e->rcode = a->rcode;
    e->until = now + ttl * SECOND;
    e->length = (uint16_t)a->length;
    memcpy(e->text, a->text, a->length);
}

void dns_cache_clear(struct dns_cache *c)
{
    for (unsigned i = 0; i < DNS_CACHE; i++)
        c->entry[i].until = 0;
}
