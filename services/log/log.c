// SPDX-License-Identifier: BSD-2-Clause
// The log service (M3; kernel §3.8): the kernel's log ring as a tree.
//
//   log     a stream, each open its own: the records still in the ring, oldest
//           first, then those that follow. One line a record, in the entry
//           grammar of system §15:
//               seq=N time=NS severity=N domain=N core=N text=WORD
//           `lost=N` is N records the ring overwrote before this reader came to
//           them. A read with `wait` is held until there is something; one
//           without answers would_block when it has had everything.
//   status  slots=N readers=N lost=N
//   ctl     the endpoint holder's: grant records (nodeserve_command)
//
// It keeps nothing of its own, so a restart loses nothing that the ring holds.
// Started with the log's memory and the endpoint to serve (VX_START_LOG,
// VX_START_EXPORT). Each argument is one grant command.
#include <nodeserve/nodeserve.h>
#include <rt/format.h>
#include <rt/string.h>
#include <textrec/textrec.h>
#include <urt/runtime.h>

// A record, its `lost` line before it, and every byte of its text quoted.
#define LINE_MAX (192 + 2 * VX_LOG_TEXT + 2)

static const struct ring_shape shape = {.flags = RING_OVERWRITE,
                                        .slot_size = VX_LOG_SLOT_SIZE,
                                        .slot_count = VX_LOG_SLOTS,
                                        .format = VX_LOG_FORMAT};

static struct {
    void *ring;
    size_t length;
    struct nodetree *tree;
    struct treenode *file;
    struct nodeserve serve;
    struct dispatcher loop;
    uint32_t readers;
    uint64_t lost;
} logd;

// One open: where it is in the ring, and what of a line it has not had.
struct reader {
    struct ring_reader ring;
    uint64_t said; // of ring.dropped
    uint32_t at, length;
    char line[LINE_MAX];
};

// The next record as text, in r->line. False: none yet.
static bool next_line(struct reader *r)
{
    struct vx_log_record record;
    if (!ring_read(&r->ring, &record))
        return false;
    size_t n = 0;
    if (r->ring.dropped != r->said) {
        n = vx_snprintf(r->line, sizeof r->line, "lost=%llu\n",
                        (unsigned long long)(r->ring.dropped - r->said));
        logd.lost += r->ring.dropped - r->said;
        r->said = r->ring.dropped;
    }
    n += vx_snprintf(r->line + n, sizeof r->line - n,
                     "seq=%llu time=%llu severity=%u domain=%u core=%u text=",
                     (unsigned long long)(r->ring.next - 1), (unsigned long long)record.time,
                     record.severity, record.domain, record.core);
    // A program chose these bytes: a line stays a line.
    char text[VX_LOG_TEXT];
    size_t length = record.length < VX_LOG_TEXT ? record.length : VX_LOG_TEXT;
    for (size_t i = 0; i < length; i++)
        text[i] = record.text[i] == '\n' || !record.text[i] ? ' ' : record.text[i];
    n += textrec_quote(r->line + n, sizeof r->line - n - 1, text, length);
    r->line[n++] = '\n';
    r->at = 0;
    r->length = (uint32_t)n;
    return true;
}

static enum node_error log_open(void *ctx, void **open)
{
    (void)ctx;
    struct reader *r = vx_alloc(sizeof *r);
    if (!r)
        return NODE_ERROR_NO_SPACE;
    if (!ring_reader_attach(&r->ring, logd.ring, logd.length, &shape)) {
        vx_free(r);
        return NODE_ERROR_IO;
    }
    logd.readers++;
    *open = r;
    return NODE_OK;
}

static void log_close(void *ctx, void *open)
{
    (void)ctx;
    logd.readers--;
    vx_free(open);
}

static enum node_error log_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                uint32_t max, uint32_t *count)
{
    (void)ctx;
    (void)offset; // a stream
    struct reader *r = open;
    uint32_t n = 0;
    while (n < max && (r->at < r->length || next_line(r))) {
        uint32_t take = r->length - r->at < max - n ? r->length - r->at : max - n;
        memcpy(buffer + n, r->line + r->at, take);
        r->at += take;
        n += take;
    }
    *count = n;
    return n || !max ? NODE_OK : NODE_ERROR_WOULD_BLOCK;
}

static const struct nodetree_file_ops log_ops = {
    .open = log_open, .close = log_close, .read = log_read};

static void state(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "slots=%u readers=%u lost=%llu\n", VX_LOG_SLOTS, logd.readers,
                    (unsigned long long)logd.lost);
}

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(logd.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&logd.serve, text, n);
}

// The kernel published: the reads that wait try again.
static void published(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    nodetree_ready_node(logd.file);
}

int vx_main(void)
{
    struct handle memory = vx_startup_handle(VX_START_LOG);
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    struct vx_info_result info;
    uint64_t at = 0;
    if (!endpoint.value || vx_info(memory, &info) != VX_OK ||
        vx_map(vx_self(), memory, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) != VX_OK)
        vx_exits(1, "log: no log or endpoint");
    logd.ring = (void *)(uintptr_t)at;
    logd.length = info.a * VX_PAGE_SIZE;
    logd.tree = nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap});
    if (!logd.tree)
        vx_exits(2, "log: no memory");
    struct treenode *root = nodetree_root(logd.tree);
    logd.file = nodetree_add_file(root, "log", &log_ops, nullptr);
    if (!logd.file || !nodetree_add_text(root, "status", state, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr))
        vx_exits(2, "log: no memory");
    nodetree_set_rights(logd.file, NODE_RIGHTS_READ);
    struct handle wake;
    if (dispatch_init(&logd.loop, &(struct dispatch_config){}) != VX_OK ||
        vx_signal_create(&wake) != VX_OK || vx_log_watch(memory, wake, 1) != VX_OK ||
        dispatch_signal(&logd.loop, wake, 1, published, nullptr) < 0 ||
        nodeserve_start(&logd.serve, &(struct nodeserve_config){.self = vx_self(),
                                                                .endpoint = endpoint,
                                                                .tree = logd.tree,
                                                                .dispatcher = &logd.loop}) != VX_OK)
        vx_exits(2, "log: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&logd.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("log: refused '%s'", vx_arg(i));
    }
    dispatch_run(&logd.loop);
    vx_exits(3, "log: the loop ended");
}
