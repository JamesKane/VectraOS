// SPDX-License-Identifier: BSD-2-Clause
// gate (M05-1; services §3.3): the one front door. It listens on TCP 17019,
// has factotum answer each handshake, and judges the host's key by the trust
// list, which it holds and rewrites. conn.c is the connections, link.c the
// calls to the services it is wired to.
//
//   status  listening=yes|no key=yes|no trust=N connections=N
//           import NAME ADDR tree=TREE dialing|ready|lost, a line for each
//   ctl     import and unimport, for a grant of `admin` (import.h); grant
//           records from the endpoint's holder (nodeserve_command)
//   n/      the imported trees
//
// Its endpoint is answered only while net and factotum answer it (§4.2): the
// launcher's heartbeat stops if either hangs.
#include "export.h"
#include "import.h"
#include "update.h"

#define PROBE_PERIOD (2 * GC_SECOND)
#define RETRY (500 * MS)

struct gate gate;

uint64_t gate_now(void)
{
    return gate.loop.config.now(gate.loop.config.ctx);
}

// ---- health ----

static void healthy(bool ok)
{
    if (ok == gate.healthy)
        return;
    if (ok) {
        int id = dispatch_server(&gate.loop, &gate.serve.carriage);
        if (id < 0)
            return;
        gate.serve.source = id;
    } else {
        dispatch_remove(&gate.loop, gate.serve.source);
        vx_print("gate: a service it needs does not answer");
    }
    gate.healthy = ok;
}

// ---- what is asked for now and then ----

static struct probe {
    struct rpc rpc;
    enum link_name link;
    const char *path;
    uint32_t max, fid;
    bool late; // its last call did not come back in time
} probes[] = {
    {.link = LINK_NET, .path = "ipifc/0/status", .max = 760},
    {.link = LINK_FACTOTUM, .path = "status", .max = 64},
    {.link = LINK_LAUNCHER, .path = "status", .max = 3000},
};
#define PROBES (sizeof probes / sizeof *probes)

static void keep(char *out, size_t size, const uint8_t *text, size_t n)
{
    n = n < size - 1 ? n : size - 1;
    memcpy(out, text, n);
    out[n] = '\0';
}

static void probed(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct probe *p = r->ctx;
    fid_clunk(&links[p->link], p->fid);
    // Healthy only while neither is late: an answer from one says nothing of the
    // other (§4.2).
    if (p->link != LINK_LAUNCHER) {
        p->late = result == -(int32_t)VX_TIMED_OUT;
        bool ok = true;
        for (unsigned i = 0; i < PROBES; i++)
            ok &= !probes[i].late;
        healthy(ok);
    }
    if (result)
        return;
    size_t n = 0;
    const uint8_t *text = read_result(reply, 1, &n);
    if (p->link == LINK_NET)
        keep(gate.net_status, sizeof gate.net_status, text, n);
    else if (p->link == LINK_FACTOTUM)
        gate.have_key = n >= 7 && !memcmp(text, "key=yes", 7);
    else
        keep(gate.services, sizeof gate.services, text, n);
}

static void probe(void)
{
    for (unsigned i = 0; i < PROBES; i++) {
        struct probe *p = &probes[i];
        struct link *l = &links[p->link];
        if (p->rpc.busy || !l->up || !(p->fid = fid_new(l)))
            continue;
        struct node_builder *b = rpc_build();
        node_build_walk(b, 0, p->fid, p->path);
        node_build_read(b, p->fid, 0, p->max, 0);
        if (!rpc_send(&p->rpc, p->link, gate_now() + CALL_WAIT, probed, p))
            fid_clunk(l, p->fid);
    }
}

// The launcher commits an auto-mode trial once gate has an address and listens.
static struct {
    struct rpc rpc;
    uint32_t fid;
    bool told;
} listens;

static void told(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    fid_clunk(&links[LINK_LAUNCHER], listens.fid);
    listens.told = !result;
}

static bool has_address(void)
{
    for (const char *at = gate.net_status; *at; at++) {
        if (!strncmp(at, " addr=", 6))
            return true;
    }
    return false;
}

static void tell_listening(void)
{
    struct link *l = &links[LINK_LAUNCHER];
    if (listens.told || listens.rpc.busy || !gate.listening || !l->up || !has_address() ||
        !(listens.fid = fid_new(l)))
        return;
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, listens.fid, "op");
    node_build_write(b, listens.fid, 0, "listening", 9, 0);
    if (!rpc_send(&listens.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, told, nullptr))
        fid_clunk(l, listens.fid);
}

// ---- the links ----

// A session that is gone takes everything on it along.
static void mend(void)
{
    for (unsigned i = 0; i < LINKS; i++) {
        struct link *l = &links[i];
        if (l->up && session_client_gone(&l->client))
            l->broken = true;
        if (l->up && l->broken) {
            // esp is not of the remote set: only what was using it ends.
            if (i == LINK_ESP) {
                update_esp_gone();
                link_drop(l);
                continue;
            }
            conns_drop_all();
            if (i == LINK_NET || i == LINK_FACTOTUM)
                imports_drop();
            if (i == LINK_NET)
                listener_drop();
            for (unsigned k = 0; k < PROBES; k++) {
                if (probes[k].link == i)
                    rpc_cancel(&probes[k].rpc);
            }
            link_drop(l);
        }
        if (!l->up)
            (void)link_attach(l, gate.ns);
    }
    export_mend(gate.ns);
}

// ---- its own tree ----

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "listening=%s key=%s trust=%u connections=%u\n",
                    gate.listening ? "yes" : "no", gate.have_key ? "yes" : "no", gate.trust.count,
                    conns_count());
    imports_status(out);
}

static void read_trust(void)
{
    static char text[GW_TRUST_TEXT_MAX + 1];
    size_t got = 0;
    if (ns_read_file(gate.ns, "/node/trust", text, sizeof text, &got))
        got = 0;
    gw_trust_parse(&gate.trust, text, got);
    if (gate.trust.skipped)
        vx_print("gate: trust: %u lines skipped, the first %u", gate.trust.skipped,
                 gate.trust.first_skipped);
    if (!gate.trust.count)
        vx_print("gate: no key is trusted: no one is let in");
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    gate.ns = ns_from_startup();
    if (!endpoint.value || !gate.ns)
        vx_exits(1, "gate: no endpoint");
    gate.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!gate.tree)
        vx_exits(2, "gate: no memory");
    struct treenode *root = nodetree_root(gate.tree);
    if (!nodetree_add_text(root, "status", status, nullptr, nullptr))
        vx_exits(2, "gate: no memory");
    import_init(root);
    if (dispatch_init(&gate.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&gate.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                .endpoint = endpoint,
                                                                .tree = gate.tree,
                                                                .dispatcher = &gate.loop}) != VX_OK)
        vx_exits(2, "gate: cannot serve");
    gate.healthy = true;
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&gate.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("gate: refused '%s'", vx_arg(i));
    }
    read_trust();
    export_init(gate.ns);
    char key[32] = {};
    size_t got = 0;
    gate.have_key = !ns_read_file(gate.ns, "/svc/factotum/status", key, sizeof key, &got) &&
                    got >= 7 && !memcmp(key, "key=yes", 7);
    if (!gate.have_key)
        vx_print("gate: no node key: not listening");

    uint64_t probe_at = 0, retry_at = 0;
    for (;;) {
        // Outside any handler: attaching waits.
        uint64_t now = gate_now();
        if (now >= retry_at) {
            mend();
            if (gate.have_key && links[LINK_NET].up && listener_idle())
                listener_start();
            bool whole = gate.listening || !gate.have_key;
            for (unsigned i = 0; i < LINKS; i++)
                whole &= links[i].up || i == LINK_ESP;
            retry_at = now + (whole ? PROBE_PERIOD : RETRY);
        }
        if (now >= probe_at) {
            probe();
            probe_at = now + PROBE_PERIOD;
        }
        tell_listening();
        uint32_t refusals = gp_refusals_due(&gate.refusals, now);
        if (refusals)
            vx_print("gate: refused %u connections; the last: %s", refusals, gate.refused_for);
        conns_tick(now);
        imports_tick(now);
        clunk_kick();

        uint64_t next = conns_deadline();
        uint64_t others[] = {probe_at, retry_at, gp_refusals_deadline(&gate.refusals),
                             imports_deadline()};
        for (unsigned i = 0; i < 4; i++)
            next = others[i] < next ? others[i] : next;
        enum vx_status s = dispatch_step(&gate.loop, next == GC_NEVER ? 0 : next ? next : 1);
        if (s != VX_OK && s != VX_TIMED_OUT && s != VX_WOULD_BLOCK)
            break;
    }
    vx_exits(3, "gate: the loop ended");
}
