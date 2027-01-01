// SPDX-License-Identifier: BSD-2-Clause
// The network service (M5; services §3.1). The protocols are lib/inet, which
// does no I/O; this gives it the card (nic.c), the time and its clients
// (conv.c).
//
//   tcp/clone    read: the number of a new conversation, owned by that open
//   tcp/N/..., udp/...  conv.c
//   ipifc/0/status  one line: what the interface has
//   ipifc/0/ctl     the settings, a line a write (inet/netconf.h); scope admin
//   ipifc/0/local   the addresses, a line each
//   iproute, arp, ndp  the routes and neighbours; scope inspect
//   ctl          the endpoint holder's: grant records (nodeserve_command)
//
// The settings are the node file `net` (/node/net, M05-1 §3.4); what ctl changes
// lasts until this program ends. Nothing else is kept: a restart loses every
// connection and asks DHCP again.
// A card or driver that goes is a link that is down; it is opened again.
#include "net.h"

struct net net;

// How often a card that is not there is looked for.
#define LOOK_NS (SECOND / 2)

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

// ---- what the stack calls ----

static void send_frame(void *ctx, const uint8_t *frame, size_t length)
{
    (void)ctx;
    nic_send(frame, length);
}

static void deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                    const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    (void)ctx;
    struct inet_udp udp;
    if (protocol == INET_PROTO_TCP) {
        tcp_input(&net.tcp, source, destination, payload, length, net_now());
    } else if (protocol == INET_PROTO_UDP &&
               inet_udp_parse(source, destination, payload, length, &udp)) {
        if (udp.destination_port == DHCP_CLIENT_PORT && inet_addr_is_v4(destination))
            dhcp_input(&net.dhcp, &udp, net_now());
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
    (void)ctx;
    if (!lease) {
        // Called from inside the stack: the connections are dropped after.
        net.relinquish = true;
        vx_print("net: address lost");
        return;
    }
    char a[INET_ADDR_TEXT], g[INET_ADDR_TEXT];
    dotted(a, lease->address);
    dotted(g, lease->router);
    vx_print("net: address %s/%u gateway %s", a, lease->prefix, g);
}

void net_input(const uint8_t *frame, size_t length)
{
    inet_input(&net.inet, frame, length, net_now());
}

// ---- the settings ----

// The IPv4 address as the settings say: one authority.
static void apply_v4(void)
{
    if (net.config.fixed) {
        bool changed = net.inet.address != net.config.address;
        dhcp_stop(&net.dhcp);
        inet_configure(&net.inet, net.config.address, net.config.prefix, net.config.gateway);
        if (changed)
            net.relinquish = true;
    } else if (net.dhcp.state == DHCP_OFF) {
        net.relinquish = net.inet.address != 0;
        dhcp_start(&net.dhcp, &net.inet, &(struct dhcp_ops){.changed = leased}, net.seed,
                   net_now());
    }
}

static void apply_v6(void)
{
    inet6_clear_static(&net.inet);
    inet6_gateway(&net.inet, &net.config.gateway6);
    if (net.config.prefix6)
        (void)inet6_add(&net.inet, &net.config.address6, net.config.prefix6, net_now());
}

void net_link(const uint8_t mac[INET_MAC], bool up)
{
    net.link = up;
    if (net.started && !memcmp(mac, net.inet.mac, INET_MAC)) {
        if (up) {
            dhcp_link_up(&net.dhcp, net_now());
            inet6_up(&net.inet, net_now());
        }
        return;
    }
    // The first card, or another one: the interface starts over. The
    // connections of the old address go; listeners stay.
    if (net.started)
        conv_drop("the interface changed", false);
    inet_init(&net.inet, mac,
              &(struct inet_ops){.send = send_frame, .deliver = deliver, .failed = failed});
    if (!net.started) {
        uint8_t secret[32];
        if (vx_random_read(secret, sizeof secret) != VX_OK)
            vx_exits(2, "net: no randomness");
        tcp_init(&net.tcp, &net.inet, &(struct tcp_ops){.accept = accept_call, .event = changed},
                 secret);
    }
    if (vx_random_read(net.seed, sizeof net.seed) != VX_OK)
        vx_exits(2, "net: no randomness");
    net.dhcp = (struct dhcp){.inet = &net.inet};
    net.started = true;
    apply_v4();
    inet6_up(&net.inet, net_now());
    apply_v6();
}

// /node/net: a line a setting. One not understood is said and skipped.
static void read_settings(struct ns *ns)
{
    static char text[1024];
    size_t got = 0;
    if (ns_read_file(ns, "/node/net", text, sizeof text, &got))
        return;
    for (size_t at = 0, line = 1; at < got; line++) {
        size_t n = 0;
        while (at + n < got && text[at + n] != '\n')
            n++;
        if (netconf_line(&net.config, text + at, n) == NETCONF_BAD)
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
static void servers(struct nodetree_text *out)
{
    char a[INET_ADDR_TEXT];
    for (unsigned i = 0; i < net.config.dns_count; i++) {
        inet_addr_format(a, &net.config.dns[i]);
        nodetree_printf(out, " dns=%s", a);
    }
    for (unsigned i = 0; i < net.dhcp.lease.dns_count; i++) {
        dotted(a, net.dhcp.lease.dns[i]);
        nodetree_printf(out, " dns=%s", a);
    }
    for (unsigned i = 0; i < INET6_DNS; i++) {
        if (!net.inet.six.dns[i].until)
            continue;
        inet_addr_format(a, &net.inet.six.dns[i].address);
        nodetree_printf(out, " dns=%s", a);
    }
}

// Only what there is: a line with no address says none.
static void interface(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "link=%s", net.link ? "up" : "down");
    if (!net.started) {
        nodetree_printf(out, "\n");
        return;
    }
    const uint8_t *m = net.inet.mac;
    nodetree_printf(out, " mac=%02x:%02x:%02x:%02x:%02x:%02x dhcp=%s", m[0], m[1], m[2], m[3], m[4],
                    m[5], dhcp_state_name(net.dhcp.state));
    char a[INET_ADDR_TEXT];
    if (net.inet.address) {
        dotted(a, net.inet.address);
        unsigned bits = 0;
        for (uint32_t mask = net.inet.mask; mask & 0x80000000u; mask <<= 1)
            bits++;
        nodetree_printf(out, " addr=%s prefix=%u", a, bits);
        if (net.inet.gateway) {
            dotted(a, net.inet.gateway);
            nodetree_printf(out, " gateway=%s", a);
        }
    }
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *six = &net.inet.six.address[i];
        if (six->state == INET6_NONE)
            continue;
        static const char *const state[] = {"", "addr6-tentative", "addr6", "addr6-deprecated",
                                            "addr6-duplicate"};
        inet_addr_format(a, &six->address);
        nodetree_printf(out, " %s=%s/%u", state[six->state], a, six->prefix);
    }
    struct inet_addr gateway = net.inet.six.gateway;
    for (unsigned i = 0; i < INET6_ROUTERS && inet_addr_any(&gateway); i++) {
        if (net.inet.six.router[i].until)
            gateway = net.inet.six.router[i].address;
    }
    if (!inet_addr_any(&gateway)) {
        inet_addr_format(a, &gateway);
        nodetree_printf(out, " gateway6=%s", a);
    }
    servers(out);
    const struct dhcp_lease *l = &net.dhcp.lease;
    if (l->address) {
        dotted(a, l->server);
        nodetree_printf(out, " server=%s lease=%u", a, l->seconds);
    }
    nodetree_printf(out, " txdropped=%llu\n", (unsigned long long)nic_dropped());
}

static void addresses(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    char a[INET_ADDR_TEXT];
    nodetree_printf(out, "127.0.0.1\n::1\n");
    if (!net.started)
        return;
    if (net.inet.address) {
        dotted(a, net.inet.address);
        nodetree_printf(out, "%s\n", a);
    }
    for (unsigned i = 0; i < INET6_ADDRESSES; i++) {
        const struct inet6_address *six = &net.inet.six.address[i];
        if (six->state != INET6_PREFERRED && six->state != INET6_DEPRECATED)
            continue;
        inet_addr_format(a, &six->address);
        nodetree_printf(out, "%s\n", a);
    }
}

static void routes(struct nodetree_text *out)
{
    char a[INET_ADDR_TEXT];
    const struct inet *s = &net.inet;
    if (s->address) {
        unsigned bits = 0;
        for (uint32_t mask = s->mask; mask & 0x80000000u; mask <<= 1)
            bits++;
        dotted(a, s->address & s->mask);
        nodetree_printf(out, "%s/%u direct ipifc/0\n", a, bits);
        if (s->gateway) {
            dotted(a, s->gateway);
            nodetree_printf(out, "0.0.0.0/0 %s ipifc/0\n", a);
        }
    }
    if (s->six.address[0].state == INET6_PREFERRED)
        nodetree_printf(out, "fe80::/64 direct ipifc/0\n");
    for (unsigned i = 0; i < INET6_PREFIXES; i++) {
        if (!s->six.onlink[i].until)
            continue;
        inet_addr_format(a, &s->six.onlink[i].prefix);
        nodetree_printf(out, "%s/%u direct ipifc/0\n", a, s->six.onlink[i].length);
    }
    if (!inet_addr_any(&s->six.gateway)) {
        inet_addr_format(a, &s->six.gateway);
        nodetree_printf(out, "::/0 %s ipifc/0\n", a);
    }
    for (unsigned i = 0; i < INET6_ROUTERS; i++) {
        if (!s->six.router[i].until)
            continue;
        inet_addr_format(a, &s->six.router[i].address);
        nodetree_printf(out, "::/0 %s ipifc/0\n", a);
    }
}

static void neighbours(struct nodetree_text *out, bool v4)
{
    static const char *const state[] = {"", "incomplete", "reachable", "stale", "probe"};
    for (unsigned i = 0; i < INET_NEIGHBOURS; i++) {
        const struct inet_neighbour *n = &net.inet.neighbour[i];
        if (n->state == INET_FREE || inet_addr_is_v4(&n->address) != v4)
            continue;
        char a[INET_ADDR_TEXT];
        inet_addr_format(a, &n->address);
        const uint8_t *m = n->mac;
        nodetree_printf(out, "%s %02x:%02x:%02x:%02x:%02x:%02x %s\n", a, m[0], m[1], m[2], m[3],
                        m[4], m[5], state[n->state]);
    }
}

// iproute, arp and ndp: what is on the network, for those who may look.
enum table { ROUTES, ARP, NDP };
static const enum table tables[] = {ROUTES, ARP, NDP};

static void table(void *ctx, struct nodetree_text *out)
{
    enum table which = *(const enum table *)ctx;
    if (!conv_permitted(INET_SCOPE_INSPECT) || !net.started)
        return;
    if (which == ROUTES)
        routes(out);
    else
        neighbours(out, which == ARP);
}

static enum node_error settings(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    if (!conv_permitted(INET_SCOPE_ADMIN))
        return NODE_ERROR_DENIED;
    enum netconf_change change = netconf_line(&net.config, text, n);
    if (change == NETCONF_BAD)
        return NODE_ERROR_INVALID;
    if (net.started && change == NETCONF_IPV4)
        apply_v4();
    if (net.started && change == NETCONF_IPV6)
        apply_v6();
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

// ---- the loop ----

static void tick(struct dispatch_timer *t)
{
    (void)t;
    uint64_t now = net_now();
    if (net.started) {
        inet_tick(&net.inet, now);
        tcp_tick(&net.tcp, now);
        dhcp_tick(&net.dhcp, now);
    }
    conv_tick(now);
}

static void arm(void)
{
    uint64_t next = conv_deadline();
    if (net.started) {
        uint64_t at[] = {inet_deadline(&net.inet), tcp_deadline(&net.tcp),
                         dhcp_deadline(&net.dhcp)};
        for (unsigned i = 0; i < 3; i++)
            next = at[i] < next ? at[i] : next;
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
    struct treenode *ipifc = nodetree_add_dir(root, "ipifc");
    struct treenode *zero = ipifc ? nodetree_add_dir(ipifc, "0") : nullptr;
    bool made = zero && nodetree_add_text(zero, "status", interface, nullptr, nullptr) &&
                nodetree_add_text(zero, "ctl", nullptr, settings, nullptr) &&
                nodetree_add_text(zero, "local", addresses, nullptr, nullptr) &&
                nodetree_add_text(root, "ctl", nullptr, control, nullptr) && conv_setup(root);
    static const char *const names[] = {"iproute", "arp", "ndp"};
    for (unsigned i = 0; made && i < 3; i++)
        made = nodetree_add_text(root, names[i], table, nullptr, (void *)&tables[i]);
    if (!made)
        vx_exits(2, "net: no memory");
    read_settings(ns);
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
    uint64_t look = 0;
    for (;;) {
        // Outside any handler: opening a port waits for devmgr and the driver.
        if (!nic_is_open() && net_now() >= look) {
            nic_open(ns);
            look = net_now() + LOOK_NS;
        }
        if (net.relinquish) {
            net.relinquish = false;
            conv_drop("the address is gone", true);
        }
        arm();
        enum vx_status status = dispatch_step(&net.loop, nic_is_open() ? 0 : look);
        if (status != VX_OK && status != VX_TIMED_OUT)
            break;
    }
    vx_exits(3, "net: the loop ended");
}
