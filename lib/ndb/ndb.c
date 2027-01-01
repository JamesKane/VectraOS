// SPDX-License-Identifier: BSD-2-Clause
#include <ndb/ndb.h>
#include <rt/string.h>
#include <textrec/textrec.h>

void ndb_clear(struct ndb *n)
{
    n->pairs = n->entries = n->lines = 0;
    n->used = 0;
}

static const char *keep(struct ndb *n, const char *text, size_t length)
{
    char *at = n->pool + n->used;
    memcpy(at, text, length);
    at[length] = '\0';
    n->used += length + 1;
    return at;
}

unsigned ndb_load(struct ndb *n, const char *text, size_t length, char *scratch)
{
    struct textrec r;
    textrec_open(&r, text, length, scratch);
    unsigned bad = 0;
    bool open = false; // an entry that an indented line may go on with
    while (textrec_line(&r) == TEXTREC_OK) {
        unsigned was_pairs = n->pairs;
        size_t was_used = n->used;
        if (!r.indented || !open) {
            open = !r.indented;
            if (open)
                n->entries++;
            else if (!bad) // indented, with nothing to go on from
                bad = r.line;
        }
        if (!open)
            continue;
        n->lines++;
        struct textrec_word w;
        enum textrec_status status;
        bool whole = true;
        while ((status = textrec_next(&r, &w)) == TEXTREC_OK) {
            size_t name = w.split, value = w.split < w.length ? w.length - w.split - 1 : 0;
            if (n->pairs == NDB_PAIRS || n->used + name + value + 2 > NDB_TEXT ||
                n->entries > UINT16_MAX) {
                whole = false;
                break;
            }
            struct ndb_pair *p = &n->pair[n->pairs];
            p->attr = keep(n, w.text, name);
            p->value = keep(n, w.text + (w.split < w.length ? w.split + 1 : w.length), value);
            p->entry = (uint16_t)(n->entries - 1);
            p->line = (uint16_t)n->lines;
            n->pairs++;
        }
        if (!whole || status == TEXTREC_UNTERMINATED) {
            n->pairs = was_pairs;
            n->used = was_used;
            if (!bad)
                bad = r.line;
        }
    }
    return bad;
}

int ndb_search(const struct ndb *n, const char *attr, const char *value, int from)
{
    for (unsigned i = 0; i < n->pairs; i++) {
        const struct ndb_pair *p = &n->pair[i];
        if ((int)p->entry >= from && !strcmp(p->attr, attr) && (!value || !strcmp(p->value, value)))
            return p->entry;
    }
    return -1;
}

const char *ndb_value(const struct ndb *n, int entry, const char *attr, const char *value,
                      const char *want)
{
    int line = -1;
    for (unsigned i = 0; attr && i < n->pairs && line < 0; i++) {
        const struct ndb_pair *p = &n->pair[i];
        if (p->entry == entry && !strcmp(p->attr, attr) && (!value || !strcmp(p->value, value)))
            line = p->line;
    }
    const char *first = nullptr;
    for (unsigned i = 0; i < n->pairs; i++) {
        const struct ndb_pair *p = &n->pair[i];
        if (p->entry != entry || strcmp(p->attr, want) != 0)
            continue;
        if (p->line == line)
            return p->value;
        if (!first)
            first = p->value;
    }
    return first;
}

static bool holds(const struct inet_addr *net, const struct inet_addr *address, unsigned bits)
{
    if (memcmp(net->b, address->b, bits / 8) != 0)
        return false;
    return !(bits % 8) || !((net->b[bits / 8] ^ address->b[bits / 8]) >> (8 - bits % 8));
}

// "/24", or "/64"; -1 for anything else.
static int mask_bits(const char *s, unsigned most)
{
    if (!s || *s++ != '/' || !*s)
        return -1;
    unsigned v = 0;
    for (; *s >= '0' && *s <= '9' && v <= most; s++)
        v = v * 10 + (unsigned)(*s - '0');
    return *s || v > most ? -1 : (int)v;
}

const char *ndb_ipnet(const struct ndb *n, const struct inet_addr *address, const char *want)
{
    const char *best = nullptr;
    int best_bits = -1;
    for (int e = ndb_search(n, "ipnet", nullptr, 0); e >= 0;
         e = ndb_search(n, "ipnet", nullptr, e + 1)) {
        const char *ip = ndb_value(n, e, nullptr, nullptr, "ip");
        const char *value = ndb_value(n, e, nullptr, nullptr, want);
        struct inet_addr net;
        if (!ip || !value || !inet_addr_parse(ip, strlen(ip), &net) ||
            inet_addr_is_v4(&net) != inet_addr_is_v4(address))
            continue;
        bool v4 = inet_addr_is_v4(&net);
        int bits = mask_bits(ndb_value(n, e, nullptr, nullptr, "ipmask"), v4 ? 32 : 128);
        if (bits < 0)
            continue;
        unsigned whole = (unsigned)bits + (v4 ? 96 : 0);
        if (holds(&net, address, whole) && (int)whole > best_bits)
            best = value, best_bits = (int)whole;
    }
    return best;
}

bool cs_parse(const char *text, size_t length, struct cs_dial *out)
{
    const char *part[3] = {text};
    size_t size[3] = {0};
    unsigned k = 0;
    for (size_t i = 0; i < length; i++) {
        unsigned char c = (unsigned char)text[i];
        if (c <= ' ' || c > '~')
            return false;
        if (c == '!') {
            if (++k > 2)
                return false;
            part[k] = text + i + 1;
        } else {
            size[k]++;
        }
    }
    if (k != 2 || size[0] != 3 || !size[1] || size[1] >= sizeof out->host || !size[2] ||
        size[2] >= sizeof out->service)
        return false;
    *out = (struct cs_dial){};
    memcpy(out->proto, part[0], 3);
    memcpy(out->host, part[1], size[1]);
    memcpy(out->service, part[2], size[2]);
    return !strcmp(out->proto, "net") || !strcmp(out->proto, "tcp") || !strcmp(out->proto, "udp");
}

static uint16_t port_of(const char *s)
{
    uint32_t v = 0;
    if (!*s)
        return 0;
    for (; *s >= '0' && *s <= '9' && v <= 65535; s++)
        v = v * 10 + (uint32_t)(*s - '0');
    return *s || v > 65535 ? 0 : (uint16_t)v;
}

uint16_t cs_port(const struct ndb *n, const char *proto, const char *service)
{
    uint16_t port = port_of(service);
    if (port)
        return port;
    int e = ndb_search(n, proto, service, 0);
    const char *value = e < 0 ? nullptr : ndb_value(n, e, proto, service, "port");
    return value ? port_of(value) : 0;
}

unsigned cs_hosts(const struct ndb *n, const char *name, struct inet_addr *out, unsigned max)
{
    unsigned count = 0;
    static const char *const keys[] = {"sys", "dom"};
    for (unsigned k = 0; k < 2; k++) {
        for (int e = ndb_search(n, keys[k], name, 0); e >= 0;
             e = ndb_search(n, keys[k], name, e + 1)) {
            for (unsigned i = 0; i < n->pairs; i++) {
                const struct ndb_pair *p = &n->pair[i];
                struct inet_addr a;
                if (p->entry != e || (strcmp(p->attr, "ip") != 0 && strcmp(p->attr, "ipv6") != 0) ||
                    !inet_addr_parse(p->value, strlen(p->value), &a))
                    continue;
                bool seen = false;
                for (unsigned j = 0; j < count; j++)
                    seen |= inet_addr_eq(&out[j], &a);
                if (!seen && count < max)
                    out[count++] = a;
            }
        }
    }
    return count;
}
