// SPDX-License-Identifier: BSD-2-Clause
// The network database (services §3.2): the entry grammar of system §15, as
// ndb(6). An entry starts at the left margin and goes on over indented lines;
// each word is attr=value. Several files are read into one, in order. Linear
// search: a home machine's database is tens of entries. And what cs makes of a
// dial string. No I/O, and no allocation.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <inet/addr.h>

#define NDB_PAIRS 1024
#define NDB_TEXT 24576
#define NDB_NAME 254 // the longest host name, with its NUL

struct ndb_pair {
    const char *attr, *value;
    uint16_t entry, line;
};

struct ndb {
    struct ndb_pair pair[NDB_PAIRS];
    unsigned pairs, entries, lines;
    char pool[NDB_TEXT];
    size_t used;
};

void ndb_clear(struct ndb *n);
// Appends the entries of one file. scratch holds length + 1 bytes. The number of
// the first line that was not taken (an open quote, or no room), or 0; a line
// not taken is left out and the rest go on.
unsigned ndb_load(struct ndb *n, const char *text, size_t length, char *scratch);
// The first entry at `from` or after holding attr=value (any value where value
// is null); -1 for none.
int ndb_search(const struct ndb *n, const char *attr, const char *value, int from);
// The value of `want` in an entry, preferring the line that holds attr=value
// (attr null: any); null if the entry has none.
const char *ndb_value(const struct ndb *n, int entry, const char *attr, const char *value,
                      const char *want);
// `want` from the most specific ipnet (ip= with ipmask=/bits) that holds the
// address and has it; null if none does.
const char *ndb_ipnet(const struct ndb *n, const struct inet_addr *address, const char *want);

// ---- cs ----

struct cs_dial {
    char proto[4]; // "net", "tcp" or "udp"
    char host[NDB_NAME];
    char service[32];
};

// "proto!host!service". False: not that.
bool cs_parse(const char *text, size_t length, struct cs_dial *out);
// The port: a number, or what the database says (proto=service port=N); 0: none.
uint16_t cs_port(const struct ndb *n, const char *proto, const char *service);
// The addresses of sys=name or dom=name entries (their ip= and ipv6=).
unsigned cs_hosts(const struct ndb *n, const char *name, struct inet_addr *out, unsigned max);
