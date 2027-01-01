// SPDX-License-Identifier: BSD-2-Clause
// Messages: every length and pointer of a reply is checked before it is used.
#include <dns/dns.h>
#include <rt/format.h>
#include <rt/string.h>

#define HEADER 12
#define CLASS_IN 1
#define TYPE_OPT 41
#define CHAIN 8 // CNAMEs followed

static uint16_t get16(const uint8_t *p)
{
    return (uint16_t)(p[0] << 8 | p[1]);
}

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)get16(p) << 16 | get16(p + 2);
}

static void put16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static const struct {
    const char *name;
    uint16_t type;
} types[] = {{"ip", DNS_A},    {"ipv6", DNS_AAAA}, {"cname", DNS_CNAME},
             {"ns", DNS_NS},   {"ptr", DNS_PTR},   {"mx", DNS_MX},
             {"txt", DNS_TXT}, {"a", DNS_A},       {"aaaa", DNS_AAAA}};

uint16_t dns_type_of(const char *name)
{
    for (unsigned i = 0; i < sizeof types / sizeof *types; i++) {
        if (!strcmp(name, types[i].name))
            return types[i].type;
    }
    return 0;
}

const char *dns_type_name(uint16_t type)
{
    for (unsigned i = 0; i < sizeof types / sizeof *types; i++) {
        if (types[i].type == type)
            return types[i].name;
    }
    return "?";
}

static bool label_byte(char c)
{
    return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
}

bool dns_name(const char *text, size_t length, char *out)
{
    if (length && text[length - 1] == '.')
        length--;
    if (!length || length >= DNS_NAME)
        return false;
    size_t label = 0;
    for (size_t i = 0; i < length; i++) {
        char c = text[i];
        if (c >= 'A' && c <= 'Z')
            c = (char)(c - 'A' + 'a');
        if (c == '.') {
            if (!label)
                return false;
            label = 0;
        } else if (!label_byte(c) || ++label > 63) {
            return false;
        }
        out[i] = c;
    }
    out[length] = '\0';
    return label > 0;
}

void dns_reverse(const struct inet_addr *a, char out[static DNS_NAME])
{
    size_t n = 0;
    if (inet_addr_is_v4(a)) {
        n = vx_snprintf(out, DNS_NAME, "%u.%u.%u.%u.in-addr.arpa", a->b[15], a->b[14], a->b[13],
                        a->b[12]);
    } else {
        for (int i = 15; i >= 0; i--)
            n += vx_snprintf(out + n, DNS_NAME - n, "%x.%x.", a->b[i] & 15, a->b[i] >> 4);
        n += vx_snprintf(out + n, DNS_NAME - n, "ip6.arpa");
    }
    out[n < DNS_NAME ? n : DNS_NAME - 1] = '\0';
}

size_t dns_query(uint8_t out[static DNS_QUERY], uint16_t id, const char *name, uint16_t type)
{
    memset(out, 0, DNS_QUERY);
    put16(out, id);
    out[2] = 1; // recursion desired
    put16(out + 4, 1);
    put16(out + 10, 1); // one additional: OPT
    size_t at = HEADER;
    if (strlen(name) >= DNS_NAME)
        return 0;
    for (const char *label = name; *label;) {
        size_t n = 0;
        while (label[n] && label[n] != '.')
            n++;
        if (!n || n > 63)
            return 0;
        out[at++] = (uint8_t)n;
        memcpy(out + at, label, n);
        at += n;
        label += n + (label[n] == '.');
    }
    out[at++] = 0;
    put16(out + at, type);
    put16(out + at + 2, CLASS_IN);
    at += 4;
    out[at++] = 0; // the root
    put16(out + at, TYPE_OPT);
    put16(out + at + 2, DNS_EDNS);
    at += 10; // class, ttl of 0, no data
    return at;
}

// The name at *at, expanded to text; *at moves past it where it stood. A label
// byte that is no name's is taken as '?', so no name holds a dot or a newline of
// its own. Pointers only go back, so it ends.
static bool name_at(const uint8_t *m, size_t length, size_t *at, char out[static DNS_NAME])
{
    size_t p = *at, n = 0, limit = length, end = 0;
    for (;;) {
        if (p >= limit)
            return false;
        uint8_t c = m[p];
        if (!c) {
            p++;
            break;
        }
        if ((c & 0xc0) == 0xc0) {
            if (p + 1 >= limit)
                return false;
            size_t to = (size_t)(c & 0x3f) << 8 | m[p + 1];
            if (!end)
                end = p + 2;
            if (to >= p)
                return false;
            limit = p; // what is pointed at ends before the pointer
            p = to;
            continue;
        }
        if (c & 0xc0 || p + 1 + c > limit || n + c + 1 >= DNS_NAME)
            return false;
        if (n)
            out[n++] = '.';
        for (unsigned i = 0; i < c; i++) {
            char b = (char)m[p + 1 + i];
            if (b >= 'A' && b <= 'Z')
                b = (char)(b - 'A' + 'a');
            out[n++] = label_byte(b) ? b : '?';
        }
        p += 1u + c;
    }
    out[n] = '\0';
    *at = end ? end : p;
    return true;
}

struct record {
    char owner[DNS_NAME];
    uint16_t type, class;
    uint32_t ttl;
    size_t data, size; // in the message
};

static bool record_at(const uint8_t *m, size_t length, size_t *at, struct record *r)
{
    if (!name_at(m, length, at, r->owner) || length - *at < 10)
        return false;
    r->type = get16(m + *at);
    r->class = get16(m + *at + 2);
    r->ttl = get32(m + *at + 4);
    if (r->ttl > INT32_MAX) // RFC 2181 §8
        r->ttl = 0;
    r->size = get16(m + *at + 8);
    r->data = *at + 10;
    if (r->size > length - r->data)
        return false;
    *at = r->data + r->size;
    return true;
}

// The record's data as text. False: not of its type's form, or too long.
static bool value(const uint8_t *m, size_t length, const struct record *r, char *out, size_t size)
{
    size_t at = r->data;
    char name[DNS_NAME];
    size_t n = 0;
    switch (r->type) {
    case DNS_A:
    case DNS_AAAA: {
        if (r->size != (r->type == DNS_A ? 4 : 16))
            return false;
        struct inet_addr a = {};
        if (r->type == DNS_A)
            a = inet_v4(get32(m + at));
        else
            memcpy(a.b, m + at, 16);
        // A "::ffff:" one in a AAAA record would pass for an IPv4 address.
        if (r->type == DNS_AAAA && inet_addr_is_v4(&a))
            return false;
        char text[INET_ADDR_TEXT];
        inet_addr_format(text, &a);
        n = vx_snprintf(out, size, "%s", text);
        break;
    }
    case DNS_CNAME:
    case DNS_NS:
    case DNS_PTR:
        if (!name_at(m, length, &at, name) || at != r->data + r->size)
            return false;
        n = vx_snprintf(out, size, "%s", name);
        break;
    case DNS_MX: {
        if (r->size < 3)
            return false;
        unsigned preference = get16(m + at);
        at += 2;
        if (!name_at(m, length, &at, name) || at != r->data + r->size)
            return false;
        n = vx_snprintf(out, size, "%u %s", preference, name);
        break;
    }
    case DNS_TXT: {
        // Its strings, joined; what is not printable ASCII is '?'.
        size_t end = r->data + r->size;
        while (at < end) {
            size_t k = m[at++];
            if (k > end - at)
                return false;
            for (size_t i = 0; i < k; i++) {
                if (n + 1 >= size)
                    return false;
                uint8_t b = m[at + i];
                out[n++] = b >= ' ' && b <= '~' ? (char)b : '?';
            }
            at += k;
        }
        break;
    }
    default:
        return false;
    }
    if (n >= size)
        return false;
    out[n] = '\0';
    return true;
}

static void line(struct dns_answer *a, const char *name, uint16_t type, const char *v)
{
    char text[DNS_NAME + 8 + DNS_NAME + 8];
    size_t n = vx_snprintf(text, sizeof text, "%s %s %s\n", name, dns_type_name(type), v);
    if (n < sizeof text && n < DNS_TEXT - a->length) {
        memcpy(a->text + a->length, text, n);
        a->length += n;
        a->text[a->length] = '\0';
    }
}

static void shorten(uint32_t *ttl, uint32_t to)
{
    if (to < *ttl)
        *ttl = to;
}

enum dns_result dns_reply(const uint8_t *m, size_t length, uint16_t id, const char *name,
                          uint16_t type, struct dns_answer *out)
{
    // A response to a plain query, with the one question we asked.
    if (length < HEADER || get16(m) != id || !(m[2] & 0x80) || m[2] & 0x78 || get16(m + 4) != 1)
        return DNS_IGNORE;
    size_t at = HEADER;
    char asked[DNS_NAME];
    if (!name_at(m, length, &at, asked) || length - at < 4 || strcmp(asked, name) != 0 ||
        get16(m + at) != type || get16(m + at + 2) != CLASS_IN)
        return DNS_IGNORE;
    at += 4;
    *out = (struct dns_answer){.rcode = m[3] & 15, .truncated = m[2] & 2, .ttl = DNS_TTL_MOST};
    if (out->truncated)
        return DNS_TRUNCATED;
    if (out->rcode != 0 && out->rcode != 3)
        return DNS_REFUSAL;
    unsigned answers = get16(m + 6), authorities = get16(m + 8);
    size_t first = at;
    // The chain from the name asked: each turn finds the CNAME of the last name.
    char current[DNS_NAME];
    memcpy(current, name, strlen(name) + 1);
    static struct record r;
    for (unsigned hop = 0; hop < CHAIN && type != DNS_CNAME; hop++) {
        bool moved = false;
        size_t p = first;
        for (unsigned i = 0; i < answers && !moved; i++) {
            if (!record_at(m, length, &p, &r))
                return DNS_REFUSAL;
            char target[DNS_NAME];
            if (r.type != DNS_CNAME || r.class != CLASS_IN || strcmp(r.owner, current) != 0 ||
                !value(m, length, &r, target, sizeof target))
                continue;
            line(out, current, DNS_CNAME, target);
            shorten(&out->ttl, r.ttl);
            memcpy(current, target, strlen(target) + 1);
            moved = true;
        }
        if (!moved)
            break;
    }
    at = first;
    for (unsigned i = 0; i < answers; i++) {
        if (!record_at(m, length, &at, &r))
            return DNS_REFUSAL;
        char v[DNS_NAME + 8];
        if (r.type != type || r.class != CLASS_IN || strcmp(r.owner, current) != 0 ||
            !value(m, length, &r, v, sizeof v))
            continue;
        line(out, current, type, v);
        shorten(&out->ttl, r.ttl);
        out->count++;
    }
    if (out->count)
        return DNS_ANSWER;
    // None: kept for what the zone's SOA says (RFC 2308 §5), and not at all
    // without one. The SOA must be of a zone that holds the name.
    uint32_t negative = 0;
    for (unsigned i = 0; i < authorities; i++) {
        if (!record_at(m, length, &at, &r))
            break;
        size_t zone = strlen(r.owner), have = strlen(current);
        if (r.type != DNS_SOA || r.class != CLASS_IN || r.size < 20 ||
            (zone && (zone > have || strcmp(current + have - zone, r.owner) != 0 ||
                      (zone < have && current[have - zone - 1] != '.'))))
            continue;
        negative = get32(m + r.data + r.size - 4);
        shorten(&negative, r.ttl);
        break;
    }
    shorten(&out->ttl, negative);
    return DNS_ANSWER;
}
