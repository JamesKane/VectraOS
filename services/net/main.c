// SPDX-License-Identifier: BSD-2-Clause
// The network service (M5; services §3.1). The protocols are lib/inet, which
// does no I/O; this gives it the card (nic.c), the time and its clients
// (conv.c).
//
//   tcp/clone    read: the number of a new conversation, owned by that open
//   tcp/N/...    conv.c
//   ipifc/0/status  one line: what the interface has
//   ctl          the endpoint holder's: grant records (nodeserve_command)
//
// Nothing of it is kept: a restart loses every connection and asks DHCP again.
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

static void deliver(void *ctx, uint8_t protocol, uint32_t source, uint32_t destination,
                    const uint8_t *payload, size_t length)
{
    (void)ctx;
    struct inet_udp udp;
    if (protocol == INET_PROTO_TCP)
        tcp_input(&net.tcp, source, destination, payload, length, net_now());
    else if (protocol == INET_PROTO_UDP &&
             inet_udp_parse(source, destination, payload, length, &udp) &&
             udp.destination_port == DHCP_CLIENT_PORT)
        dhcp_input(&net.dhcp, &udp, net_now());
}

static void failed(void *ctx, uint8_t protocol, uint32_t destination, enum inet_unreachable why,
                   uint16_t mtu, const uint8_t *head, size_t length)
{
    (void)ctx;
    (void)mtu;
    if (protocol == INET_PROTO_TCP)
        tcp_unreachable(&net.tcp, destination, why, head, length);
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

static void dotted(char out[16], uint32_t a)
{
    size_t n = vx_snprintf(out, 16, "%u.%u.%u.%u", a >> 24, a >> 16 & 255, a >> 8 & 255, a & 255);
    out[n < 16 ? n : 15] = '\0';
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
    char a[16], g[16];
    dotted(a, lease->address);
    dotted(g, lease->router);
    vx_print("net: address %s/%u gateway %s", a, lease->prefix, g);
}

void net_input(const uint8_t *frame, size_t length)
{
    inet_input(&net.inet, frame, length, net_now());
}

void net_link(const uint8_t mac[INET_MAC], bool up)
{
    net.link = up;
    if (net.started && !memcmp(mac, net.inet.mac, INET_MAC)) {
        if (up)
            dhcp_link_up(&net.dhcp, net_now());
        return;
    }
    // The first card, or another one: the interface starts over. The
    // connections of the old address go; listeners stay.
    if (net.started)
        conv_drop_all("the interface changed");
    inet_init(&net.inet, mac,
              &(struct inet_ops){.send = send_frame, .deliver = deliver, .failed = failed});
    if (!net.started) {
        uint8_t secret[32];
        if (vx_random_read(secret, sizeof secret) != VX_OK)
            vx_exits(2, "net: no randomness");
        tcp_init(&net.tcp, &net.inet, &(struct tcp_ops){.accept = accept_call, .event = changed},
                 secret);
    }
    uint8_t seed[32];
    if (vx_random_read(seed, sizeof seed) != VX_OK)
        vx_exits(2, "net: no randomness");
    dhcp_start(&net.dhcp, &net.inet, &(struct dhcp_ops){.changed = leased}, seed, net_now());
    net.started = true;
}

// ---- the tree ----

static const char *dhcp_state_name(enum dhcp_state s)
{
    static const char *const names[] = {"off",      "selecting", "requesting", "checking", "bound",
                                        "renewing", "rebinding", "rebooting",  "waiting"};
    return names[s];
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
    const struct dhcp_lease *l = &net.dhcp.lease;
    if (l->address) {
        char a[16], g[16], s[16];
        dotted(a, l->address);
        dotted(g, l->router);
        dotted(s, l->server);
        nodetree_printf(out, " addr=%s prefix=%u", a, l->prefix);
        if (l->router)
            nodetree_printf(out, " gateway=%s", g);
        for (unsigned i = 0; i < l->dns_count; i++) {
            char d[16];
            dotted(d, l->dns[i]);
            nodetree_printf(out, " dns=%s", d);
        }
        nodetree_printf(out, " server=%s lease=%u", s, l->seconds);
    }
    nodetree_printf(out, " txdropped=%llu\n", (unsigned long long)nic_dropped());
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
    if (!zero || !nodetree_add_text(zero, "status", interface, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr) || !conv_setup(root))
        vx_exits(2, "net: no memory");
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
            conv_drop_all("the address is gone");
        }
        arm();
        enum vx_status status = dispatch_step(&net.loop, nic_is_open() ? 0 : look);
        if (status != VX_OK && status != VX_TIMED_OUT)
            break;
    }
    vx_exits(3, "net: the loop ended");
}
