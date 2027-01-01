// SPDX-License-Identifier: BSD-2-Clause
// The connection server and DNS (M05; services §3.2), in net's tree.
//
//   cs    write a dial string, proto!host!service (proto net, tcp or udp; host
//         a name, an address or '*'); read the lines "clonefile address!port"
//         to try, in order. The clone files are relative to the caller's /net.
//         write "refresh": the database is read again and the cache forgotten
//   dns   write "name [type]" (type ip, ipv6, cname, ns, ptr, mx or txt; ip if
//         none; an address with ptr); read the lines "name type value"
//   ctl   the endpoint holder's: grant records (nodeserve_command)
//
// Each open is one request at a time, and reads of it wait for the answer. The
// answer comes from the database (/etc/ndb/common, then /data/lib/ndb/local if
// there is one), the cache, or a DNS server: one of the database's `dns=` for
// our network (ipnet), else one the interface was told of (ipifc/0/status).
// Nothing is kept across a restart but the files.
#include <dns/dns.h>
#include <ndb/ndb.h>
#include "ndb.h"

enum {
    REQUESTS = 16,
    PER_GRANT = 4,
    FOUND = 8,      // addresses of one host
    TEXT = 1024,    // of one answer
    INPUT = 320,    // of one request
    TCP_MOST = 4096 // of a reply over TCP: more than we would keep
};
#define UDP_WAIT (2 * SECOND)
#define TCP_WAIT (5 * SECOND)

enum step { STATUS, CLONE, CONNECT, QUERY, ANSWER };

struct request {
    bool used, working, is_cs;
    uint64_t grant;
    enum node_error error; // of the finished one
    char text[TEXT];
    size_t length;

    // What was asked.
    struct cs_dial dial;
    char name[DNS_NAME];
    uint16_t type;

    // What net said of the interface.
    struct inet_addr server[DNS_SERVERS];
    unsigned servers;
    bool six_first; // a global IPv6 address and a way out

    // The names to look up, one after another, and what was found.
    uint16_t lookup[2];
    unsigned lookups, looking;
    struct inet_addr found[FOUND];
    unsigned nfound;
    bool failed; // a lookup got no answer

    // The query going on.
    struct dns_resolve resolve;
    enum step step;
    struct rpc rpc;
    uint32_t fid_owner, fid_ctl, fid_data;
    unsigned conv;
    uint8_t reply[2 + TCP_MOST];
    size_t got;
};

struct dispatcher loop;
static struct request requests[REQUESTS];
static struct nodetree *tree;
static struct nodeserve serve;
static struct ns *ns;
static struct ndb db;
static struct dns_cache cache;
static struct nodetree_source cs_source, dns_source;
static bool reload = true;

uint64_t ndb_now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * SECOND + ticks % hz * SECOND / hz;
}

static uint16_t random16(void)
{
    uint16_t r = 0;
    if (vx_random_read(&r, sizeof r) != VX_OK)
        vx_exits(2, "ndb: no randomness");
    return r;
}

static void load_database(void)
{
    static const char *const files[] = {"/etc/ndb/common", "/data/lib/ndb/local"};
    static char text[16384], scratch[16385];
    ndb_clear(&db);
    for (unsigned i = 0; i < 2; i++) {
        size_t got = 0;
        int32_t e = ns_read_file(ns, files[i], text, sizeof text, &got);
        if (e) { // the second is there once there is a volume
            if (!i)
                vx_print("ndb: %s cannot be read", files[i]);
            continue;
        }
        unsigned bad = ndb_load(&db, text, got, scratch);
        if (bad)
            vx_print("ndb: %s:%u: not taken", files[i], bad);
    }
    dns_cache_clear(&cache);
}

// ---- finishing ----

static void drop_conversation(struct request *q)
{
    fid_clunk(q->fid_data);
    fid_clunk(q->fid_ctl);
    fid_clunk(q->fid_owner);
    q->fid_owner = q->fid_ctl = q->fid_data = 0;
}

static void finish(struct request *q, enum node_error error)
{
    drop_conversation(q);
    q->working = false;
    q->error = error;
    if (error)
        q->length = 0;
    nodetree_ready(tree, q->is_cs ? &cs_source : &dns_source);
}

static void append(struct request *q, const char *s, size_t n)
{
    if (n <= TEXT - q->length) {
        memcpy(q->text + q->length, s, n);
        q->length += n;
    }
}

static void put_line(struct request *q, const char *fmt_proto, const struct inet_addr *a,
                     uint16_t port)
{
    char text[INET_ADDR_TEXT] = "*", line[96];
    if (a)
        inet_addr_format(text, a);
    size_t n = vx_snprintf(line, sizeof line, "%s/clone %s!%u\n", fmt_proto, text, port);
    append(q, line, n < sizeof line ? n : sizeof line - 1);
}

// The lines of cs: of each protocol that has the service, each address, the
// family we can best reach first. a null: "*".
static void answer_cs(struct request *q)
{
    static const char *const protos[] = {"tcp", "udp"};
    bool star = !strcmp(q->dial.host, "*"), any = false, known = false;
    for (unsigned p = 0; p < 2; p++) {
        bool net = !strcmp(q->dial.proto, "net");
        if (!net && strcmp(q->dial.proto, protos[p]) != 0)
            continue;
        uint16_t port = cs_port(&db, protos[p], q->dial.service);
        // "net!" with a number is a stream.
        if (!port ||
            (net && p == 1 && port && q->dial.service[0] >= '0' && q->dial.service[0] <= '9'))
            continue;
        known = true;
        if (star) {
            put_line(q, protos[p], nullptr, port);
            any = true;
            continue;
        }
        for (unsigned pass = 0; pass < 2; pass++) {
            bool six = (pass == 0) == q->six_first;
            for (unsigned i = 0; i < q->nfound; i++) {
                if (inet_addr_is_v4(&q->found[i]) != six) {
                    put_line(q, protos[p], &q->found[i], port);
                    any = true;
                }
            }
        }
    }
    finish(q, any ? NODE_OK : known && q->failed ? NODE_ERROR_IO : NODE_ERROR_NOT_FOUND);
}

static void take_addresses(struct request *q, const char *text, size_t n)
{
    for (size_t at = 0; at < n;) {
        size_t end = at;
        while (end < n && text[end] != '\n')
            end++;
        // "name type value": the value of an ip or ipv6 line.
        size_t v = end;
        while (v > at && text[v - 1] != ' ')
            v--;
        struct inet_addr a;
        if (inet_addr_parse(text + v, end - v, &a) && q->nfound < FOUND)
            q->found[q->nfound++] = a;
        at = end + 1;
    }
}

static void next_lookup(struct request *q);
static void query_next(struct request *q);

// A lookup's answer, from a server or the cache.
static void answered(struct request *q, uint8_t rcode, const char *text, size_t length)
{
    drop_conversation(q);
    if (q->is_cs)
        take_addresses(q, text, length);
    else
        append(q, text, length);
    (void)rcode;
    q->looking++;
    next_lookup(q);
}

static void next_lookup(struct request *q)
{
    if (q->looking >= q->lookups) {
        if (q->is_cs)
            answer_cs(q);
        else
            finish(q, q->length ? NODE_OK : q->failed ? NODE_ERROR_IO : NODE_ERROR_NOT_FOUND);
        return;
    }
    uint16_t type = q->lookup[q->looking];
    const struct dns_entry *e = dns_cache_find(&cache, q->name, type, ndb_now());
    if (e) {
        answered(q, e->rcode, e->text, e->length);
        return;
    }
    dns_resolve_start(&q->resolve, q->name, type, q->server, q->servers);
    query_next(q);
}

// ---- one query: a conversation of net's ----

static bool number(const uint8_t *text, size_t n, unsigned *out)
{
    unsigned v = 0;
    size_t i = 0;
    while (i < n && text[i] >= '0' && text[i] <= '9' && v < 1000)
        v = v * 10 + (unsigned)(text[i++] - '0');
    *out = v;
    return i > 0;
}

static void conv_path(char out[32], const struct request *q, const char *name)
{
    size_t k = vx_snprintf(out, 32, "%s/%u/%s", q->resolve.tcp ? "tcp" : "udp", q->conv, name);
    out[k < 32 ? k : 31] = '\0';
}

static uint64_t wait_of(const struct request *q)
{
    return ndb_now() + (q->resolve.tcp ? TCP_WAIT : UDP_WAIT);
}

static void stepped(struct rpc *r, int32_t result, const struct node_batch_reply *reply);

static void send_step(struct request *q, uint64_t deadline)
{
    if (!rpc_send(&q->rpc, deadline, stepped, q)) {
        q->failed = true;
        finish(q, NODE_ERROR_IO);
    }
}

static void open_conversation(struct request *q)
{
    q->fid_owner = fid_new();
    if (!q->fid_owner) {
        finish(q, NODE_ERROR_NO_SPACE);
        return;
    }
    q->step = CLONE;
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, q->fid_owner, q->resolve.tcp ? "tcp/clone" : "udp/clone");
    node_build_read(b, q->fid_owner, 0, 15, 0);
    send_step(q, ndb_now() + CALL_WAIT);
}

// The next server's turn, or the end of this name's lookup.
static void query_next(struct request *q)
{
    drop_conversation(q);
    if (!dns_resolve_next(&q->resolve, random16())) {
        q->failed = true;
        q->looking++;
        next_lookup(q);
        return;
    }
    open_conversation(q);
}

static void connect_server(struct request *q)
{
    const struct inet_addr *server = &q->resolve.server[(q->resolve.turn - 1) % q->resolve.servers];
    char path[32], line[64], address[INET_ADDR_TEXT];
    inet_addr_format(address, server);
    size_t n = vx_snprintf(line, sizeof line, "connect %s!%u", address, DNS_PORT);
    q->fid_ctl = fid_new();
    if (!q->fid_ctl) {
        finish(q, NODE_ERROR_NO_SPACE);
        return;
    }
    conv_path(path, q, "ctl");
    q->step = CONNECT;
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, q->fid_ctl, path);
    // Held for a TCP connection until there is one or none.
    node_build_write(b, q->fid_ctl, 0, line, (uint32_t)n, q->resolve.tcp ? NODE_IO_FLAGS_WAIT : 0);
    send_step(q, wait_of(q));
}

static void send_query(struct request *q)
{
    static uint8_t message[2 + DNS_QUERY];
    size_t n = dns_query(message + 2, q->resolve.id, q->resolve.name, q->resolve.type);
    q->fid_data = fid_new();
    if (!n || !q->fid_data) {
        finish(q, NODE_ERROR_NO_SPACE);
        return;
    }
    // Over TCP each message has its length before it (RFC 1035 §4.2.2).
    message[0] = (uint8_t)(n >> 8);
    message[1] = (uint8_t)n;
    char path[32];
    conv_path(path, q, "data");
    q->step = QUERY;
    q->got = 0;
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, q->fid_data, path);
    node_build_write(b, q->fid_data, 0, q->resolve.tcp ? message : message + 2,
                     (uint32_t)(q->resolve.tcp ? n + 2 : n), NODE_IO_FLAGS_WAIT);
    send_step(q, wait_of(q));
}

static void read_answer(struct request *q)
{
    q->step = ANSWER;
    struct node_builder *b = rpc_build();
    size_t room = sizeof q->reply - q->got;
    node_build_read(b, q->fid_data, 0, (uint32_t)room, NODE_IO_FLAGS_WAIT);
    send_step(q, wait_of(q));
}

static void judge(struct request *q, const uint8_t *message, size_t length)
{
    static struct dns_answer answer;
    switch (dns_resolve_reply(&q->resolve, message, length, &answer)) {
    case DNS_IGNORE:
        if (q->resolve.tcp) {
            query_next(q);
        } else {
            q->got = 0;
            read_answer(q);
        }
        break;
    case DNS_ANSWER:
        dns_cache_keep(&cache, q->resolve.name, q->resolve.type, &answer, ndb_now());
        answered(q, answer.rcode, answer.text, answer.length);
        break;
    case DNS_TRUNCATED: // the same server, over TCP
        drop_conversation(q);
        open_conversation(q);
        break;
    case DNS_REFUSAL:
        query_next(q);
        break;
    }
}

static void stepped(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct request *q = r->ctx;
    if (result) {
        query_next(q); // refused, unreachable or too slow: another
        return;
    }
    size_t n = 0;
    const uint8_t *data;
    switch (q->step) {
    case CLONE:
        data = read_result(reply, 1, &n);
        if (!number(data, n, &q->conv))
            query_next(q);
        else
            connect_server(q);
        break;
    case CONNECT:
        send_query(q);
        break;
    case QUERY:
        read_answer(q);
        break;
    case ANSWER:
        data = read_result(reply, 0, &n);
        if (!q->resolve.tcp) {
            judge(q, data, n);
            break;
        }
        if (!n || n > sizeof q->reply - q->got) {
            query_next(q); // closed, or more than we take
            break;
        }
        memcpy(q->reply + q->got, data, n);
        q->got += n;
        size_t want = q->got < 2 ? 2 : 2 + ((size_t)q->reply[0] << 8 | q->reply[1]);
        if (want > sizeof q->reply)
            query_next(q);
        else if (q->got < 2 || q->got < want)
            read_answer(q);
        else
            judge(q, q->reply + 2, want - 2);
        break;
    case STATUS:
        break;
    }
}

// ---- a request ----

// What the database holds of the name: lines for dns, addresses for cs.
static bool from_database(struct request *q)
{
    struct inet_addr a[FOUND];
    unsigned count = cs_hosts(&db, q->name, a, FOUND);
    if (!count)
        return false;
    for (unsigned i = 0; i < count; i++) {
        if (q->is_cs) {
            q->found[q->nfound++] = a[i];
        } else if (inet_addr_is_v4(&a[i]) == (q->type == DNS_A)) {
            char text[INET_ADDR_TEXT], line[DNS_NAME + INET_ADDR_TEXT + 8];
            inet_addr_format(text, &a[i]);
            size_t n =
                vx_snprintf(line, sizeof line, "%s %s %s\n", q->name, dns_type_name(q->type), text);
            append(q, line, n < sizeof line ? n : sizeof line - 1);
        }
    }
    return true;
}

// The interface is known: what to look up, and who to ask.
static void start_lookups(struct request *q)
{
    struct inet_addr literal;
    if (q->is_cs) {
        if (!strcmp(q->dial.host, "*")) {
            answer_cs(q);
            return;
        }
        if (inet_addr_parse(q->dial.host, strlen(q->dial.host), &literal)) {
            q->found[q->nfound++] = literal;
            answer_cs(q);
            return;
        }
        if (!dns_name(q->dial.host, strlen(q->dial.host), q->name)) {
            finish(q, NODE_ERROR_INVALID);
            return;
        }
        if (from_database(q)) {
            answer_cs(q);
            return;
        }
        q->lookup[0] = DNS_AAAA;
        q->lookup[1] = DNS_A;
        q->lookups = 2;
    } else {
        if ((q->type == DNS_A || q->type == DNS_AAAA) && from_database(q)) {
            finish(q, q->length ? NODE_OK : NODE_ERROR_NOT_FOUND);
            return;
        }
        q->lookup[0] = q->type;
        q->lookups = 1;
    }
    next_lookup(q);
}

static bool word_is(const char *w, size_t n, const char *prefix)
{
    size_t k = strlen(prefix);
    return n >= k && !memcmp(w, prefix, k);
}

// ipifc/0/status: our addresses, the ways out and the DNS servers told.
static void interface(struct request *q, const char *text, size_t n)
{
    struct inet_addr ours = {}, dns;
    bool global6 = false, route6 = false;
    struct inet_addr told[DNS_SERVERS];
    unsigned count = 0;
    for (size_t at = 0; at < n;) {
        size_t end = at;
        while (end < n && text[end] != ' ' && text[end] != '\n')
            end++;
        const char *w = text + at;
        size_t length = end - at;
        if (word_is(w, length, "addr=")) {
            (void)inet_addr_parse(w + 5, length - 5, &ours);
        } else if (word_is(w, length, "addr6=") && !word_is(w + 6, length - 6, "fe80:")) {
            global6 = true;
        } else if (word_is(w, length, "gateway6=")) {
            route6 = true;
        } else if (word_is(w, length, "dns=") && count < DNS_SERVERS &&
                   inet_addr_parse(w + 4, length - 4, &dns)) {
            told[count++] = dns;
        }
        at = end + 1;
    }
    q->six_first = global6 && route6;
    // The database's server for our network before the ones told.
    const char *set = inet_addr_any(&ours) ? nullptr : ndb_ipnet(&db, &ours, "dns");
    if (set && inet_addr_parse(set, strlen(set), &dns)) {
        q->server[q->servers++] = dns;
        return;
    }
    memcpy(q->server, told, count * sizeof *told);
    q->servers = count;
}

static void status_read(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct request *q = r->ctx;
    fid_clunk(q->fid_owner);
    q->fid_owner = 0;
    if (!result) {
        size_t n = 0;
        const uint8_t *data = read_result(reply, 1, &n);
        interface(q, (const char *)data, n);
    }
    start_lookups(q);
}

static void begin(struct request *q)
{
    q->working = true;
    q->error = NODE_OK;
    q->length = q->nfound = q->servers = 0;
    q->lookups = q->looking = 0;
    q->failed = q->six_first = false;
    q->step = STATUS;
    q->fid_owner = link_up() ? fid_new() : 0;
    if (!q->fid_owner) {
        start_lookups(q); // the database may do
        return;
    }
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, q->fid_owner, "ipifc/0/status");
    node_build_read(b, q->fid_owner, 0, 2048, 0);
    if (!rpc_send(&q->rpc, ndb_now() + CALL_WAIT, status_read, q)) {
        fid_clunk(q->fid_owner);
        q->fid_owner = 0;
        start_lookups(q);
    }
}

static void stop(struct request *q)
{
    rpc_cancel(&q->rpc);
    drop_conversation(q);
    q->working = false;
}

// The words of "name [type]".
static bool dns_request(struct request *q, const char *s, size_t n)
{
    size_t split = 0;
    while (split < n && s[split] != ' ')
        split++;
    char type[8] = "ip";
    if (split < n) {
        size_t k = n - split - 1;
        if (!k || k >= sizeof type)
            return false;
        memcpy(type, s + split + 1, k);
        type[k] = '\0';
    }
    q->type = dns_type_of(type);
    struct inet_addr address;
    if (q->type == DNS_PTR && inet_addr_parse(s, split, &address)) {
        dns_reverse(&address, q->name);
        return true;
    }
    return q->type && dns_name(s, split, q->name);
}

// ---- the files ----

static enum node_error open_request(void *ctx, void **open)
{
    uint64_t grant = nodetree_session_grant(nodetree_caller(tree));
    unsigned held = 0;
    struct request *q = nullptr;
    for (unsigned i = 0; i < REQUESTS; i++) {
        held += requests[i].used && requests[i].grant == grant;
        if (!requests[i].used && !q)
            q = &requests[i];
    }
    if (!q || (grant && held >= PER_GRANT))
        return NODE_ERROR_NO_SPACE;
    q->used = true;
    q->working = false;
    q->is_cs = ctx != nullptr;
    q->grant = grant;
    q->error = NODE_OK;
    q->length = 0;
    *open = q;
    return NODE_OK;
}

static void close_request(void *ctx, void *open)
{
    (void)ctx;
    struct request *q = open;
    stop(q);
    q->used = false;
}

static enum node_error write_request(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                     uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)offset;
    struct request *q = open;
    *count = size;
    size_t n = size && data[size - 1] == '\n' ? size - 1 : size;
    const char *s = (const char *)data;
    if (n > INPUT)
        return NODE_ERROR_INVALID;
    stop(q);
    q->length = 0;
    q->error = NODE_OK;
    if (q->is_cs && n == 7 && !memcmp(s, "refresh", 7)) {
        reload = true;
        return NODE_OK;
    }
    if (q->is_cs ? !cs_parse(s, n, &q->dial) : !dns_request(q, s, n))
        return NODE_ERROR_INVALID;
    begin(q);
    return NODE_OK;
}

static enum node_error read_request(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                    uint32_t max, uint32_t *count)
{
    (void)ctx;
    struct request *q = open;
    *count = 0;
    if (q->working)
        return NODE_ERROR_WOULD_BLOCK;
    if (q->error)
        return q->error;
    if (offset < q->length) {
        size_t n = q->length - offset < max ? (size_t)(q->length - offset) : max;
        memcpy(buffer, q->text + offset, n);
        *count = (uint32_t)n;
    }
    return NODE_OK;
}

static const struct nodetree_file_ops request_ops = {
    .open = open_request, .close = close_request, .read = read_request, .write = write_request};

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    if (nodetree_session_grant(nodetree_caller(tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&serve, text, n);
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    ns = ns_from_startup();
    if (!endpoint.value || !ns)
        vx_exits(1, "ndb: no endpoint");
    tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!tree)
        vx_exits(2, "ndb: no memory");
    struct treenode *root = nodetree_root(tree);
    struct treenode *cs = nodetree_add_file(root, "cs", &request_ops, root);
    struct treenode *dns = nodetree_add_file(root, "dns", &request_ops, nullptr);
    if (!cs || !dns || !nodetree_add_text(root, "ctl", nullptr, control, nullptr))
        vx_exits(2, "ndb: no memory");
    nodetree_set_rights(cs, NODE_RIGHTS_READ | NODE_RIGHTS_WRITE);
    nodetree_set_rights(dns, NODE_RIGHTS_READ | NODE_RIGHTS_WRITE);
    nodetree_set_source(cs, &cs_source);
    nodetree_set_source(dns, &dns_source);
    if (dispatch_init(&loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&serve, &(struct nodeserve_config){.self = vx_self(),
                                                           .endpoint = endpoint,
                                                           .tree = tree,
                                                           .dispatcher = &loop}) != VX_OK)
        vx_exits(2, "ndb: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("ndb: refused '%s'", vx_arg(i));
    }
    uint64_t look = 0;
    for (;;) {
        // Outside any handler: reading files and attaching wait.
        if (reload) {
            reload = false;
            load_database();
        }
        if (link_broken()) {
            for (unsigned i = 0; i < REQUESTS; i++) {
                if (requests[i].used && requests[i].working) {
                    rpc_cancel(&requests[i].rpc);
                    requests[i].fid_owner = requests[i].fid_ctl = requests[i].fid_data = 0;
                    finish(&requests[i], NODE_ERROR_IO);
                }
            }
            link_drop();
        }
        if (!link_up() && ndb_now() >= look) {
            (void)link_attach(ns);
            look = ndb_now() + SECOND;
        }
        enum vx_status status = dispatch_step(&loop, link_up() ? 0 : look);
        if (status != VX_OK && status != VX_TIMED_OUT)
            break;
    }
    vx_exits(3, "ndb: the loop ended");
}
