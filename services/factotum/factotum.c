// SPDX-License-Identifier: BSD-2-Clause
// factotum (M05-1 §2, §3.3; services §3.5). The node's private key is here and
// in the launcher; gate gets transport keys only.
//
//   auth    one open is one auth session: <authik/authik.h>
//   status  key=yes|no sessions=N
//   ctl     the endpoint holder's: grant records (nodeserve_command)
//
// It asks nothing about trust: that is gate's list alone.
#include <authik/authik.h>
#include <nodeserve/nodeserve.h>
#include <ns/ns.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define SESSIONS 16 // auth sessions at once (§6)

static struct {
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
    uint8_t key[NOISE_KEY];
    bool have_key;
    uint32_t sessions;
} f;

static enum node_error auth_open(void *ctx, void **open)
{
    (void)ctx;
    if (f.sessions == SESSIONS)
        return NODE_ERROR_NO_SPACE;
    struct authik *a = vx_alloc(sizeof *a);
    if (!a)
        return NODE_ERROR_NO_SPACE;
    f.sessions++;
    *open = a;
    return NODE_OK;
}

// Closing without accept forgets the handshake.
static void auth_close(void *ctx, void *open)
{
    (void)ctx;
    authik_wipe(open);
    vx_free(open);
    f.sessions--;
}

static bool granted(void *ctx, const char *word)
{
    return nodeserve_has_word(&f.serve, ctx, word);
}

static enum node_error auth_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)offset; // each write is one call
    struct authik *a = open;
    *count = 0;
    // The caller may share the memory the bytes are in: one copy is judged.
    uint8_t call[AUTHIK_WRITE_MAX], ephemeral[NOISE_KEY] = {};
    if (size > sizeof call)
        return NODE_ERROR_INVALID;
    memcpy(call, data, size);
    if (authik_wants_ephemeral(a, call, size) &&
        vx_random_read(ephemeral, sizeof ephemeral) != VX_OK)
        return NODE_ERROR_IO;
    struct nodetree_session *who = nodetree_caller(f.tree);
    enum authik_result r =
        authik_write(a, f.have_key ? f.key : nullptr, granted, who, ephemeral, call, size);
    crypto_wipe(ephemeral, sizeof ephemeral);
    crypto_wipe(call, sizeof call);
    static const enum node_error errors[] = {
        [AUTHIK_OK] = NODE_OK,
        [AUTHIK_DENIED] = NODE_ERROR_DENIED,
        [AUTHIK_INVALID] = NODE_ERROR_INVALID,
        [AUTHIK_NO_KEY] = NODE_ERROR_NOT_FOUND,
        [AUTHIK_FAILED] = NODE_ERROR_IO,
    };
    *count = r == AUTHIK_OK ? size : 0;
    return errors[r];
}

static enum node_error auth_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)ctx;
    struct authik *a = open;
    *count = 0;
    if (offset >= a->length)
        return NODE_OK;
    *count = a->length - offset < max ? (uint32_t)(a->length - offset) : max;
    memcpy(buffer, a->out + offset, *count);
    // The transport keys are given once (§2).
    if (a->state == AUTHIK_OVER && offset + *count == a->length) {
        crypto_wipe(a->out, sizeof a->out);
        a->length = 0;
    }
    return NODE_OK;
}

static const struct nodetree_file_ops auth_ops = {
    .open = auth_open, .close = auth_close, .read = auth_read, .write = auth_write};

static void status(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "key=%s sessions=%u\n", f.have_key ? "yes" : "no", f.sessions);
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(f.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&f.serve, text, n);
}

// The key is read once; the launcher keeps the only other copy.
static void read_key(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return;
    uint8_t text[NOISE_KEY + 1];
    size_t got = 0;
    if (!ns_read_file(ns, "/node/key", text, sizeof text, &got) && got == NOISE_KEY) {
        memcpy(f.key, text, NOISE_KEY);
        f.have_key = true;
    }
    crypto_wipe(text, sizeof text);
    ns_free(ns);
}

int vx_main(void)
{
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    if (!endpoint.value)
        vx_exits(1, "factotum: no endpoint");
    read_key();
    // A draw blocks until the generator is seeded and cannot be cancelled, so
    // one is made before this is ready to answer (§4.1).
    uint8_t first[NOISE_KEY];
    if (vx_random_read(first, sizeof first) != VX_OK)
        vx_exits(2, "factotum: no randomness");
    crypto_wipe(first, sizeof first);
    f.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!f.tree)
        vx_exits(2, "factotum: no memory");
    struct treenode *root = nodetree_root(f.tree);
    struct treenode *auth = nodetree_add_file(root, "auth", &auth_ops, nullptr);
    if (!auth || !nodetree_add_text(root, "status", status, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr))
        vx_exits(2, "factotum: no memory");
    nodetree_set_rights(auth, NODE_RIGHTS_READ | NODE_RIGHTS_WRITE);
    if (dispatch_init(&f.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&f.serve, &(struct nodeserve_config){.self = vx_self(),
                                                             .endpoint = endpoint,
                                                             .tree = f.tree,
                                                             .dispatcher = &f.loop}) != VX_OK)
        vx_exits(2, "factotum: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&f.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("factotum: refused '%s'", vx_arg(i));
    }
    vx_print("factotum: ready, %s", f.have_key ? "with the node key" : "no node key");
    dispatch_run(&f.loop);
    vx_exits(3, "factotum: the loop ended");
}
