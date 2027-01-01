// SPDX-License-Identifier: BSD-2-Clause
// DNS (RFC 1035, EDNS0 of RFC 6891, negative answers of RFC 2308) as a stub
// resolver needs it: a query built, a reply judged, what may be kept, and which
// server to ask next. A reply is taken only if it answers what was asked, and of
// its records only those of the name asked and of its CNAME chain. No I/O: the
// random source port and "only from the server asked" are the socket's, a
// connected UDP conversation of net's.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <inet/addr.h>

#define DNS_PORT 53
#define DNS_NAME 254   // text, with its NUL; no trailing dot
#define DNS_EDNS 1232  // what we say we take over UDP
#define DNS_QUERY 512  // room a query needs
#define DNS_TEXT 480   // of an answer's lines
#define DNS_SERVERS 4
#define DNS_CACHE 512
#define DNS_TTL_MOST 86400u // a day: nothing is kept longer

enum dns_type : uint16_t {
    DNS_A = 1,
    DNS_NS = 2,
    DNS_CNAME = 5,
    DNS_SOA = 6,
    DNS_PTR = 12,
    DNS_MX = 15,
    DNS_TXT = 16,
    DNS_AAAA = 28,
};

// "ip" or "a", "ipv6" or "aaaa", "cname", "ns", "ptr", "mx", "txt"; 0: none.
uint16_t dns_type_of(const char *name);
const char *dns_type_name(uint16_t type);
// Letters, digits, '-' and '_' in labels of 1 to 63, dots between, one dot at the
// end allowed and dropped. out is DNS_NAME bytes, made lower case. False: no.
bool dns_name(const char *text, size_t length, char *out);
// The name a pointer query for an address asks.
void dns_reverse(const struct inet_addr *address, char out[static DNS_NAME]);

// The query's length, or 0 if the name cannot be written.
size_t dns_query(uint8_t out[static DNS_QUERY], uint16_t id, const char *name, uint16_t type);

struct dns_answer {
    uint8_t rcode; // 0, or 3 for no such name
    bool truncated;
    // "name type value" lines: the CNAME chain, then the records asked for. What
    // does not fit is left out.
    char text[DNS_TEXT];
    size_t length;
    unsigned count; // of records of the type asked
    uint32_t ttl;   // of the shortest; of a negative answer, the SOA's
};

enum dns_result {
    DNS_IGNORE,    // not an answer to this: wait for one
    DNS_ANSWER,    // out is what there is, records or none
    DNS_REFUSAL,   // the server could not: ask another
    DNS_TRUNCATED, // ask again over TCP
};

enum dns_result dns_reply(const uint8_t *message, size_t length, uint16_t id, const char *name,
                          uint16_t type, struct dns_answer *out);

// ---- which server next ----

struct dns_resolve {
    char name[DNS_NAME];
    uint16_t type, id;
    struct inet_addr server[DNS_SERVERS];
    unsigned servers, turn; // turns taken: each server twice
    bool tcp;
};

void dns_resolve_start(struct dns_resolve *r, const char *name, uint16_t type,
                       const struct inet_addr *server, unsigned servers);
// The server to send to now and how (r->tcp), with the query's id drawn from
// `random`; null: none is left.
const struct inet_addr *dns_resolve_next(struct dns_resolve *r, uint16_t random);
// A reply from the server last given. DNS_ANSWER ends it; DNS_TRUNCATED: the
// same server again over TCP (r->tcp is set); DNS_REFUSAL: dns_resolve_next.
enum dns_result dns_resolve_reply(struct dns_resolve *r, const uint8_t *message, size_t length,
                                  struct dns_answer *out);

// ---- the cache ----

struct dns_entry {
    char name[DNS_NAME];
    uint16_t type, length;
    uint8_t rcode;
    uint64_t until; // 0: free
    char text[DNS_TEXT];
};

struct dns_cache {
    struct dns_entry entry[DNS_CACHE];
};

// The entry that holds it still, or null. Times are nanoseconds.
const struct dns_entry *dns_cache_find(const struct dns_cache *c, const char *name, uint16_t type,
                                       uint64_t now);
// Keeps an answer for its time (none for 0), over the one nearest its end.
void dns_cache_keep(struct dns_cache *c, const char *name, uint16_t type,
                    const struct dns_answer *a, uint64_t now);
void dns_cache_clear(struct dns_cache *c);
