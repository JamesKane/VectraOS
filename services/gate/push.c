// SPDX-License-Identifier: BSD-2-Clause
// push, run, warmboot and commit (M05-1 §3.2, M05-2): gate judges who asks and
// hands the work to the launcher's /svc/launcher/push, which alone holds the
// bytes and makes anything of them. One push or run at a time, over all
// connections: closing the connection abandons the push, or kills the program,
// since gate then lets go of the file that stands for it.
#include "transfer.h"

#define PENDING (192u * 1024) // of a push, between the socket and the launcher
#define CHUNK 16384u          // of one write to the launcher
#define OUTPUT 4096u          // of one read of a program's output
#define COMMAND 4096u

enum phase : uint8_t {
    P_NONE,
    P_STARTING, // the first call is in flight
    P_RECEIVING,
    P_COMMITTING,
    P_OUTPUT,
    P_EXIT,
};

static struct {
    struct conn *conn;
    enum phase phase;
    enum gc_op op;
    struct rpc rpc;
    uint32_t fid_ctl, fid_data, fid_exit;
    uint8_t pending[PENDING];
    size_t have, writing;
    bool ended; // the host's data is whole
} job;

// A push's records are large; one connection has this at a time.
static uint8_t input_buffer[GW_FRAME_MAX];

static void release(void)
{
    rpc_cancel(&job.rpc);
    fid_clunk(&links[LINK_LAUNCHER], job.fid_ctl);
    fid_clunk(&links[LINK_LAUNCHER], job.fid_data);
    fid_clunk(&links[LINK_LAUNCHER], job.fid_exit);
    job.fid_ctl = job.fid_data = job.fid_exit = 0;
    job.phase = P_NONE;
    job.conn = nullptr;
}

// Sends the reply that ends the connection.
static void refuse(enum gp_status status, const char *text)
{
    struct conn *c = job.conn;
    release();
    conn_answer(c, status, text);
}

static const char *why_of(int32_t result, enum gp_status *status)
{
    *status = GP_FAILED;
    switch (result) {
    case NODE_ERROR_INVALID:
        *status = GP_BAD;
        return "the launcher did not take it: not as it should be";
    case NODE_ERROR_EXISTS:
        *status = GP_BUSY;
        return "busy";
    case NODE_ERROR_DENIED:
        *status = GP_DENIED;
        return "refused: a pushed manifest may not ask for that";
    case NODE_ERROR_UNSUPPORTED:
        return "refused: built for another system";
    case NODE_ERROR_NOT_FOUND:
        return "not there: push it first";
    case NODE_ERROR_NO_SPACE:
        return "no room";
    case NODE_ERROR_IO:
        return "not what was announced";
    default:
        return "the launcher does not answer";
    }
}

// The outcome of a data operation, after its reply: a line, and a status.
static void report(int32_t result, uint32_t code, const char *line)
{
    struct conn *c = job.conn;
    enum gp_status status;
    if (result)
        line = why_of(result, &status), code = status;
    release();
    uint8_t exit[GW_STATUS];
    gw_put_status(exit, code);
    if ((*line && !conn_record(c, GW_DATA, line, strlen(line))) ||
        !conn_record(c, GW_END, nullptr, 0) || !conn_record(c, GW_EXIT, exit, sizeof exit))
        return;
    conn_last(c);
    conn_send(c);
}

// ---- push ----

static void pump(void);

static void wrote_data(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    if (result) {
        report(result, 0, "");
        return;
    }
    memmove(job.pending, job.pending + job.writing, job.have - job.writing);
    job.have -= job.writing;
    job.writing = 0;
    pump();
}

static void committed(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    report(result, 0, result ? "" : "stored\n");
}

static void pump(void)
{
    if (job.phase != P_RECEIVING || job.rpc.busy)
        return;
    struct conn *c = job.conn;
    if (job.have) {
        job.writing = job.have < CHUNK ? job.have : CHUNK;
        node_build_write(rpc_build(), job.fid_data, 0, job.pending, job.writing, 0);
        if (!rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, wrote_data, nullptr))
            report(NODE_ERROR_IO, 0, "");
    } else if (job.ended) {
        job.phase = P_COMMITTING;
        node_build_write(rpc_build(), job.fid_ctl, 0, "commit", 6, 0);
        if (!rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, committed, nullptr))
            report(NODE_ERROR_IO, 0, "");
    }
    if (job.phase == P_RECEIVING)
        conn_read_more(c);
}

static void begun(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    if (result) {
        enum gp_status status;
        const char *why = why_of(result, &status);
        refuse(status, why);
        return;
    }
    job.phase = P_RECEIVING;
    conn_expect_data(job.conn, input_buffer, sizeof input_buffer);
    conn_answer(job.conn, GP_OK, "");
}

// ---- run ----

static void exited(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    if (result) {
        report(result, 0, "");
        return;
    }
    size_t n = 0;
    const uint8_t *text = read_result(reply, r->ops - 1, &n);
    uint64_t code = 0, cause = 0;
    size_t at = 5;
    for (; at < n && text[at] >= '0' && text[at] <= '9'; at++)
        code = code * 10 + (uint64_t)(text[at] - '0');
    for (at += 7; at < n && text[at] >= '0' && text[at] <= '9'; at++)
        cause = cause * 10 + (uint64_t)(text[at] - '0');
    // Not an exit of its own: the host is told what it was.
    static char line[256];
    size_t k = 0;
    if (cause != 1) {
        k = vx_snprintf(line, sizeof line, "run: ended not by itself: %.*s", (int)n, text);
        code = 125;
    }
    line[k < sizeof line ? k : sizeof line - 1] = '\0';
    report(0, code > 255 ? 255 : (uint32_t)code, line);
}

static void more_output(void);

static void output(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    if (result) {
        report(result, 0, "");
        return;
    }
    size_t n = 0;
    const uint8_t *data = read_result(reply, r->ops - 1, &n);
    struct conn *c = job.conn;
    if (n) {
        if (!conn_record(c, GW_DATA, data, n))
            return;
        conn_send(c);
        more_output();
        return;
    }
    job.phase = P_EXIT;
    // Clunked by release, which is what frees the number.
    job.fid_exit = fid_new(&links[LINK_LAUNCHER]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, job.fid_exit, "push/exit");
    node_build_read(b, job.fid_exit, 0, 256, 0);
    if (!job.fid_exit ||
        !rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, exited, nullptr))
        report(NODE_ERROR_IO, 0, "");
}

// Read only with room for what it may give.
static void more_output(void)
{
    if (job.phase != P_OUTPUT || job.rpc.busy || !conn_room(job.conn, OUTPUT + 64))
        return;
    node_build_read(rpc_build(), job.fid_data, 0, OUTPUT, NODE_IO_FLAGS_WAIT);
    if (!rpc_send(&job.rpc, LINK_LAUNCHER, 0, output, nullptr))
        report(NODE_ERROR_IO, 0, "");
}

static void started(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    if (result) {
        enum gp_status status;
        const char *why = why_of(result, &status);
        refuse(status, why);
        return;
    }
    fid_clunk(&links[LINK_LAUNCHER], job.fid_ctl); // the run file's
    job.fid_ctl = 0;
    job.phase = P_OUTPUT;
    struct conn *c = job.conn;
    conn_answer(c, GP_OK, "");
    if (job.conn != c)
        return; // it went
    more_output();
}

// ---- warmboot and commit ----

static void done(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    gate.alone = false;
    struct conn *c = job.conn;
    bool warm = job.op == GC_OP_WARMBOOT;
    release();
    if (!result) {
        conn_answer(c, GP_OK, warm ? "warm booting" : "confirmed");
        return;
    }
    if (!warm && result == NODE_ERROR_UNSUPPORTED) {
        conn_answer(c, GP_NOT_BUILT, "commit of a trial is not built yet");
        return;
    }
    enum gp_status status;
    const char *why = why_of(result, &status);
    conn_answer(c, status,
                warm && result == NODE_ERROR_INVALID ? "nothing pushed to warm boot into" : why);
}

// ---- the request ----

static bool append(char *text, size_t *n, const char *word, char separator)
{
    size_t k = strlen(word);
    if (*n + k + 1 > COMMAND)
        return false;
    memcpy(text + *n, word, k);
    text[*n + k] = separator;
    *n += k + 1;
    return true;
}

// Opens the file, writes it, and calls back.
static bool ask(const char *path, uint32_t *fid, const void *text, size_t n, rpc_done *then)
{
    *fid = fid_new(&links[LINK_LAUNCHER]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, *fid, path);
    node_build_write(b, *fid, 0, text, n, 0);
    return *fid && rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, then, nullptr);
}

void transfer_request(struct conn *c, enum gc_op op, const struct gw_request *r)
{
    static char text[COMMAND + 1];
    size_t n = 0;
    if (job.phase != P_NONE) {
        conn_answer(c, GP_BUSY, "another push, run or warm boot is going on");
        return;
    }
    if (gc_op_info(op)->alone && gate.alone) {
        conn_answer(c, GP_BUSY, "another such operation is running");
        return;
    }
    job.conn = c;
    job.op = op;
    job.phase = P_STARTING;
    job.have = job.writing = 0;
    job.ended = false;
    bool ok = true;
    switch (op) {
    case GC_OP_PUSH:
        // The items follow the stamp; their data follows the reply.
        ok = append(text, &n, "begin", ' ');
        for (unsigned i = 1; ok && i < r->count; i++)
            ok = append(text, &n, r->word[i], ' ');
        if (ok) {
            n--;
            job.fid_data = fid_new(&links[LINK_LAUNCHER]);
            job.fid_ctl = fid_new(&links[LINK_LAUNCHER]);
            struct node_builder *b = rpc_build();
            node_build_walk(b, 0, job.fid_data, "push/data");
            node_build_walk(b, 0, job.fid_ctl, "push/ctl");
            // The data file is opened first, so that letting go of it abandons.
            node_build_write(b, job.fid_data, 0, nullptr, 0, 0);
            node_build_write(b, job.fid_ctl, 0, text, n, 0);
            ok = job.fid_data && job.fid_ctl &&
                 rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, begun, nullptr);
        }
        break;
    case GC_OP_RUN:
        for (unsigned i = 1; ok && i < r->count; i++)
            ok = append(text, &n, r->word[i], '\0');
        if (ok) {
            job.fid_data = fid_new(&links[LINK_LAUNCHER]);
            job.fid_ctl = fid_new(&links[LINK_LAUNCHER]);
            struct node_builder *b = rpc_build();
            // out is opened first (a read of nothing), so that the program is
            // never without the file whose end kills it.
            node_build_walk(b, 0, job.fid_data, "push/out");
            node_build_read(b, job.fid_data, 0, 0, 0);
            node_build_walk(b, 0, job.fid_ctl, "push/run");
            node_build_write(b, job.fid_ctl, 0, text, n, 0);
            ok = job.fid_data && job.fid_ctl &&
                 rpc_send(&job.rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, started, nullptr);
        }
        break;
    case GC_OP_WARMBOOT:
        gate.alone = true;
        ok = ask("push/ctl", &job.fid_ctl, "warmboot", 8, done);
        break;
    default: { // commit
        const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
        size_t k =
            vx_snprintf(text, sizeof text, "stamp=%016llx", (unsigned long long)support->abi_stamp);
        text[k < COMMAND ? k : COMMAND - 1] = '\0';
        if (strcmp(r->word[1], text)) {
            release();
            conn_answer(c, GP_DENIED, "that is not the build that is running");
            return;
        }
        gate.alone = true;
        ok = ask("push/ctl", &job.fid_ctl, "confirm", 7, done);
    }
    }
    if (!ok) {
        if (gc_op_info(op)->alone) // else it is another's
            gate.alone = false;
        refuse(GP_FAILED, "the launcher does not answer");
    }
}

// ---- the host's data ----

bool transfer_data(struct conn *c, const uint8_t *data, size_t n)
{
    if (job.conn != c || job.phase != P_RECEIVING || job.ended || n > PENDING - job.have)
        return false;
    memcpy(job.pending + job.have, data, n);
    job.have += n;
    pump();
    return true;
}

bool transfer_end(struct conn *c)
{
    if (job.conn != c || job.phase != P_RECEIVING || job.ended)
        return false;
    job.ended = true;
    pump();
    return true;
}

bool transfer_may_read(const struct conn *c)
{
    // Room for a read's bytes and a record that they may complete.
    return job.conn != c || job.phase != P_RECEIVING || PENDING - job.have >= 2 * GW_FRAME_MAX;
}

void transfer_wrote(struct conn *c)
{
    if (job.conn == c)
        more_output();
}

void transfer_closed(struct conn *c)
{
    if (job.conn != c)
        return;
    if (gc_op_info(job.op)->alone)
        gate.alone = false;
    release();
}
