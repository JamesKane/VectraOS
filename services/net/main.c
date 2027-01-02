// SPDX-License-Identifier: BSD-2-Clause
// The network service (M5; services §3.1). The protocols are lib/inet, which
// does no I/O; this gives it the card (nic.c), the time and its clients
// (conv.c).
//
// There is an interface for each card with a wire (nic.c), up to
// INET_INTERFACES, and one TCP over
// them all (inet's set, which says by which one a datagram leaves).
//
//   tcp/clone    read: the number of a new conversation, owned by that open
//   tcp/N/..., udp/...  conv.c
//   ipifc/N/status  one line: what the interface has
//   ipifc/N/ctl     the settings, a line a write (inet/netconf.h); scope admin
//   ipifc/N/local   the addresses, a line each
//   iproute, arp, ndp  the routes and neighbours; scope inspect
//   ctl          the endpoint holder's: grant records (nodeserve_command)
//
// The settings of interface 0 are the node file `net` (/node/net, M05-1 §3.4);
// the others ask DHCP until told otherwise. What ctl changes lasts until this
// program ends: the node file is read only (M05-1 §3.4). Nothing else is kept: a restart loses
// every connection and asks DHCP again. A card or driver that goes is a link that is down; it is
// opened again.
#include "net.h"

struct net net;

// How often cards are looked for: often while one is missing and for a while
// after the start, when drivers are still coming up; then seldom, for one more.
#define LOOK_NS (SECOND / 2)
#define LOOK_SETTLED_NS (10 * SECOND)
#define SETTLE_NS (30 * SECOND)

uint64_t net_now(void)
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

uint32_t net_random(void)
{
    uint32_t r = 0;
    if (vx_random_read(&r, sizeof r) != VX_OK)
        vx_exits(2, "net: no randomness");
    return r;
}

struct inet *net_stack(void)
{
    return &net.iface[0]->inet;
}

// ---- what the stack calls ----

static void send_frame(void *ctx, const uint8_t *frame, size_t length)
{
    const struct iface *f = ctx;
    nic_send(f->index, frame, length);
}

static void deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                    const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    struct iface *f = ctx;
    struct inet_udp udp;
    if (protocol == INET_PROTO_TCP) {
        tcp_input(&net.tcp, source, destination, payload, length, net_now());
    } else if (protocol == INET_PROTO_UDP &&
               inet_udp_parse(source, destination, payload, length, &udp)) {
        if (udp.destination_port == DHCP_CLIENT_PORT && inet_addr_is_v4(destination))
            dhcp_input(&f->dhcp, &udp, net_now());
        else
            conv_udp_input(source, destination, &udp);
    }
}

static void failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                   enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    (void)ctx;
    if (protocol == INET_PROTO_TCP)
        tcp_unreachable(&net.tcp, destination, why, mtu, head, length);
    else if (protocol == INET_PROTO_UDP)
        conv_udp_failed(destination, why, head, length);
}

static struct tcp_conn *accept_call(void *ctx, struct tcp_conn *listener)
{
    (void)ctx;
    return conv_accept(listener);
}

static void changed(void *ctx, struct tcp_conn *c)
{
    (void)ctx;
    conv_event(c);
}

static void dotted(char out[INET_ADDR_TEXT], uint32_t a)
{
    const struct inet_addr address = inet_v4(a);
    inet_addr_format(out, &address);
}

static void leased(void *ctx, const struct dhcp_lease *lease)
{
    const struct iface *f = ctx;
    if (!lease) {
        // Called from inside the stack: the connections are dropped after.
        net.relinquish = true;
        vx_print("net: address lost on ipifc/%u", f->index);
        return;
    }
    char a[INET_ADDR_TEXT], g[INET_ADDR_TEXT];
    dotted(a, lease->address);
    dotted(g, lease->router);
    vx_print("net: address %s/%u gateway %s on ipifc/%u", a, lease->prefix, g, f->index);
}

void net_input(unsigned index, const uint8_t *frame, size_t length)
{
    inet_input(&net.iface[index]->inet, frame, length, net_now());
}

// ---- the settings ----

// The IPv4 address as the settings say: one authority.
static void apply_v4(struct iface *f)
{
    if (f->config.fixed) {
        bool changed = f->inet.address != f->config.address;
        dhcp_stop(&f->dhcp);
        inet_configure(&f->inet, f->config.address, f->config.prefix, f->config.gateway);
        if (changed)
            net.relinquish = true;
    } else if (f->dhcp.state == DHCP_OFF) {
        net.relinquish |= f->inet.address != 0;
        dhcp_start(&f->dhcp, &f->inet, &(struct dhcp_ops){.changed = leased, .ctx = f}, f->seed,
                   net_now());
    }
}

static void apply_v6(struct iface *f)
{
    inet6_gateway(&f->inet, &f->config.gateway6);
    (void)inet6_static(&f->inet, &f->config.address6, f->config.prefix6, net_now());
}

// The interface's stack, with this address on the wire, and its place in the set.
static void stack_init(struct iface *f, const uint8_t mac[INET_MAC])
{
    inet_init(
        &f->inet, mac,
        &(struct inet_ops){.send = send_frame, .deliver = deliver, .failed = failed, .ctx = f});
    (void)inet_join(&net.set, &f->inet); // room for every index
}

void net_link(unsigned index, const uint8_t mac[INET_MAC], bool up)
{
    struct iface *f = net.iface[index];
    f->link = up;
    if (f->started && !memcmp(mac, f->inet.mac, INET_MAC)) {
        f->inet.down = false;
        if (up) {
            dhcp_link_up(&f->dhcp, net_now());
            inet6_up(&f->inet, net_now());
        }
        return;
    }
    // The first card of this number, or another one: the interface starts over.
    // The connections on its old addresses go; listeners stay.
    bool again = f->started;
    stack_init(f, mac);
    if (again)
        conv_drop("the interface changed");
    if (vx_random_read(f->seed, sizeof f->seed) != VX_OK)
        vx_exits(2, "net: no randomness");
    f->dhcp = (struct dhcp){.inet = &f->inet};
    f->started = net.started = true;
    apply_v4(f);
    inet6_up(&f->inet, net_now());
    apply_v6(f);
}

void net_unlink(unsigned index)
{
    net.iface[index]->link = false;
    net.iface[index]->inet.down = true;
}

// /node/net: a line a setting. One not understood is said and skipped.
static void read_settings(struct ns *ns, struct netconf *config)
{
    static char text[1024];
    size_t got = 0;
    if (ns_read_file(ns, "/node/net", text, sizeof text, &got))
        return;
    for (size_t at = 0, line = 1; at < got; line++) {
        size_t n = 0;
        while (at + n < got && text[at + n] != '\n')
            n++;
        if (netconf_line(config, text + at, n) == NETCONF_BAD)
            vx_print("net: /node/net:%llu: not understood", (unsigned long long)line);
        at += n + 1;
    }
}

// ---- the tree ----

static const char *dhcp_state_name(enum dhcp_state s)
{
    static const char *const names[] = {"off",      "selecting", "requesting", "checking", "bound",
                                        "renewing", "rebinding", "rebooting",  "waiting"};
    return names[s];
}

// The DNS servers, best first: the settings', DHCP's, a router's.
static void servers(const struct iface *f, struct nodetree_text *out)
{
    char a[INET_ADDR_TEXT];
    for (unsigned i = 0; i < f->config.dns_count; i++) {
        inet_addr_format(a, &f->config.dns[i]);
        nodetree_printf(out, " dns=%s", a);
    }
    for (unsigned i = 0; i < f->dhcp.lease.dns_count; i++) {
        dotted(a, f->dhcp.lease.dns[i]);
        nodetree_printf(out, " dns=%s", a);
    }
    for (unsigned i = 0; i < INET6_DNS; i++) {
        if (!f->inet.six.dns[i].until)
            continue;
        inet_addr_format(a, &f->inet.six.dns[i].address);
        nodetree_printf(out, " dns=%s", a);
    }
}

// Only what there is: a line with no address says none.
static void interface(void *ctx, struct nodetree_text *out)
{
    const struct iface *f = ctx;
    nodetree_printf(out, "link=%s", f->link ? "up" : "down");
    if (f->dma[0])
        nodetree_printf(out, " %s", f->dma);
    if (!f->started) {
        nodetree_printf(out, "\n");
        return;
    }
    const uint8_t *m = f->inet.mac;
    nodetree_printf(out, " mac=%02x:%02x:%02x:%02x:%02x:%02x dhcp=%s", m[0], m[1], m[2], m[3], m[4],
                    m[5], dhcp_state_name(f->dhcp.state));
    char a[INET_ADDR_TEXT];
    if (f->inet.address) {
        dotted(a, f->inet.address);
        unsigned bits = 0;
        for (uint32_t mask = f->inet.mask; mask & 0x80000000u; mask <<= 1)
            bits++;
        nodetree_printf(out, " addr=%s prefix=%u", a, bits);
        if (f->inet.gateway) {
            dotted(a, f->inet.gateway);
            nodetree_printf(out, " gateway=%s", a);
        }
    }
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *six = &f->inet.six.address[i];
        if (six->state == INET6_NONE)
            continue;
        static const char *const state[] = {"", "addr6-tentative", "addr6", "addr6-deprecated",
                                            "addr6-duplicate"};
        inet_addr_format(a, &six->address);
        nodetree_printf(out, " %s=%s/%u", state[six->state], a, six->prefix);
    }
    struct inet_addr gateway = f->inet.six.gateway;
    for (unsigned i = 0; i < INET6_ROUTERS && inet_addr_any(&gateway); i++) {
        if (f->inet.six.router[i].until)
            gateway = f->inet.six.router[i].address;
    }
    if (!inet_addr_any(&gateway)) {
        inet_addr_format(a, &gateway);
        nodetree_printf(out, " gateway6=%s", a);
    }
    servers(f, out);
    const struct dhcp_lease *l = &f->dhcp.lease;
    if (l->address) {
        dotted(a, l->server);
        nodetree_printf(out, " server=%s lease=%u", a, l->seconds);
    }
    nodetree_printf(out, " txdropped=%llu\n", (unsigned long long)nic_dropped(f->index));
}

static void addresses(void *ctx, struct nodetree_text *out)
{
    const struct iface *f = ctx;
    char a[INET_ADDR_TEXT];
    if (!f->index) // loopback is the host's, said once
        nodetree_printf(out, "127.0.0.1\n::1\n");
    if (!f->started)
        return;
    if (f->inet.address) {
        dotted(a, f->inet.address);
        nodetree_printf(out, "%s\n", a);
    }
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *six = &f->inet.six.address[i];
        if (six->state != INET6_PREFERRED && six->state != INET6_DEPRECATED)
            continue;
        inet_addr_format(a, &six->address);
        nodetree_printf(out, "%s\n", a);
    }
}

static void routes(const struct iface *f, struct nodetree_text *out)
{
    char a[INET_ADDR_TEXT];
    const struct inet *s = &f->inet;
    unsigned n = f->index;
    if (s->address) {
        unsigned bits = 0;
        for (uint32_t mask = s->mask; mask & 0x80000000u; mask <<= 1)
            bits++;
        dotted(a, s->address & s->mask);
        nodetree_printf(out, "%s/%u direct ipifc/%u\n", a, bits, n);
        if (s->gateway) {
            dotted(a, s->gateway);
            nodetree_printf(out, "0.0.0.0/0 %s ipifc/%u\n", a, n);
        }
    }
    if (s->six.address[0].state == INET6_PREFERRED)
        nodetree_printf(out, "fe80::/64 direct ipifc/%u\n", n);
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        if (!s->six.onlink[i].until)
            continue;
        inet_addr_format(a, &s->six.onlink[i].prefix);
        nodetree_printf(out, "%s/%u direct ipifc/%u\n", a, s->six.onlink[i].length, n);
    }
    if (!inet_addr_any(&s->six.gateway)) {
        inet_addr_format(a, &s->six.gateway);
        nodetree_printf(out, "::/0 %s ipifc/%u\n", a, n);
    }
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        if (!s->six.router[i].until)
            continue;
        inet_addr_format(a, &s->six.router[i].address);
        nodetree_printf(out, "::/0 %s ipifc/%u\n", a, n);
    }
}

static void neighbours(const struct iface *f, struct nodetree_text *out, bool v4)
{
    static const char *const state[] = {"", "incomplete", "reachable", "stale", "probe"};
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        const struct inet_neighbour *n = &f->inet.neighbour[i];
        if (n->state == INET_FREE || inet_addr_is_v4(&n->address) != v4)
            continue;
        char a[INET_ADDR_TEXT];
        inet_addr_format(a, &n->address);
        const uint8_t *m = n->mac;
        nodetree_printf(out, "%s %02x:%02x:%02x:%02x:%02x:%02x %s ipifc/%u\n", a, m[0], m[1], m[2],
                        m[3], m[4], m[5], state[n->state], f->index);
    }
}

// iproute, arp and ndp: what is on the network, for those who may look.
enum table { ROUTES, ARP, NDP };
static const enum table tables[] = {ROUTES, ARP, NDP};

static void table(void *ctx, struct nodetree_text *out)
{
    enum table which = *(const enum table *)ctx;
    if (!conv_permitted(INET_SCOPE_INSPECT))
        return;
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        const struct iface *f = net.iface[i];
        if (!f || !f->started)
            continue;
        if (which == ROUTES)
            routes(f, out);
        else
            neighbours(f, out, which == ARP);
    }
}

static enum node_error settings(void *ctx, const char *text, size_t n)
{
    struct iface *f = ctx;
    if (!conv_permitted(INET_SCOPE_ADMIN))
        return NODE_ERROR_DENIED;
    enum netconf_change change = netconf_line(&f->config, text, n);
    if (change == NETCONF_BAD)
        return NODE_ERROR_INVALID;
    if (f->started && change == NETCONF_IPV4)
        apply_v4(f);
    if (f->started && change == NETCONF_IPV6)
        apply_v6(f);
    return NODE_OK;
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(net.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&net.serve, text, n);
}

// ---- the interfaces ----

static struct treenode *ipifc;

bool net_add_interface(unsigned index)
{
    if (net.iface[index])
        return true;
    struct iface *f = vx_alloc(sizeof *f);
    if (!f)
        return false;
    memset(f, 0, sizeof *f);
    f->index = index;
    char name[4];
    size_t n = vx_snprintf(name, sizeof name, "%u", index);
    name[n < sizeof name ? n : sizeof name - 1] = '\0';
    struct treenode *dir = nodetree_add_dir(ipifc, name);
    if (!dir || !nodetree_add_text(dir, "status", interface, nullptr, f) ||
        !nodetree_add_text(dir, "ctl", nullptr, settings, f) ||
        !nodetree_add_text(dir, "local", addresses, nullptr, f)) {
        if (dir)
            nodetree_remove(dir);
        vx_free(f);
        return false;
    }
    // A stack with no card yet: loopback works, and what is sent is dropped.
    static const uint8_t none[INET_MAC];
    stack_init(f, none);
    net.iface[index] = f;
    return true;
}

// ---- the loop ----

static void tick(struct dispatch_timer *t)
{
    (void)t;
    uint64_t now = net_now();
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        struct iface *f = net.iface[i];
        if (!f)
            continue;
        inet_tick(&f->inet, now);
        if (f->started)
            dhcp_tick(&f->dhcp, now);
    }
    tcp_tick(&net.tcp, now);
    conv_tick(now);
}

static void arm(void)
{
    uint64_t next = conv_deadline(), at = tcp_deadline(&net.tcp);
    next = at < next ? at : next;
    for (unsigned i = 0; i < INET_INTERFACES; i++) {
        const struct iface *f = net.iface[i];
        if (!f)
            continue;
        at = inet_deadline(&f->inet);
        next = at < next ? at : next;
        at = f->started ? dhcp_deadline(&f->dhcp) : INET_NEVER;
        next = at < next ? at : next;
    }
    if (next == INET_NEVER)
        dispatch_timer_cancel(&net.loop, &net.timer);
    else
        dispatch_timer_arm(&net.loop, &net.timer, next ? next : 1, 0, tick);
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    struct ns *ns = ns_from_startup();
    if (!endpoint.value || !ns)
        vx_exits(1, "net: no endpoint");
    net.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!net.tree)
        vx_exits(2, "net: no memory");
    struct treenode *root = nodetree_root(net.tree);
    ipifc = nodetree_add_dir(root, "ipifc");
    bool made = ipifc && net_add_interface(0) &&
                nodetree_add_text(root, "ctl", nullptr, control, nullptr) && conv_setup(root);
    static const char *const names[] = {"iproute", "arp", "ndp"};
    for (unsigned i = 0; made && i < 3; i++)
        made = nodetree_add_text(root, names[i], table, nullptr, (void *)&tables[i]);
    if (!made)
        vx_exits(2, "net: no memory");
    uint8_t secret[32];
    if (vx_random_read(secret, sizeof secret) != VX_OK)
        vx_exits(2, "net: no randomness");
    tcp_init(&net.tcp, net_stack(), &(struct tcp_ops){.accept = accept_call, .event = changed},
             secret);
    read_settings(ns, &net.iface[0]->config);
    if (dispatch_init(&net.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&net.serve, &(struct nodeserve_config){.self = vx_self(),
                                                               .endpoint = endpoint,
                                                               .tree = net.tree,
                                                               .dispatcher = &net.loop}) != VX_OK)
        vx_exits(2, "net: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&net.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("net: refused '%s'", vx_arg(i));
    }
    uint64_t began = net_now(), looked = 0;
    for (;;) {
        uint64_t now = net_now();
        uint64_t every = nic_waiting() || now - began < SETTLE_NS ? LOOK_NS : LOOK_SETTLED_NS;
        // Outside any handler: opening a port waits for devmgr and the driver.
        if (!looked || now >= looked + every) {
            nic_open(ns);
            looked = net_now();
        }
        for (unsigned i = 0; i < INET_INTERFACES; i++) {
            struct iface *f = net.iface[i];
            if (f && f->inet.lost) {
                f->inet.lost = false;
                net.relinquish = true;
            }
        }
        if (net.relinquish) {
            net.relinquish = false;
            conv_drop("the address is gone");
        }
        arm();
        enum vx_status status = dispatch_step(&net.loop, looked + every);
        if (status != VX_OK && status != VX_TIMED_OUT)
            break;
    }
    vx_exits(3, "net: the loop ended");
}
