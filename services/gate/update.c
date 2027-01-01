// SPDX-License-Identifier: BSD-2-Clause
// gate's end of update, commit, rollback and reboot (M05-1 §3). gate judges the
// role and moves the bytes; what may be written is `esp`'s to say, and what may
// be done with the system the launcher's.
#include "update.h"

#define SLOW (60 * GC_SECOND) // an operation that waits for the disk
#define PIECE NODE_MAX_IO     // of one write to esp
#define STAGING (256u * 1024) // of the host's data not yet written
#define PAUSE (128u * 1024)
#define UPLOAD_READ 8192u
#define FILES 4

static_assert(PAUSE + GW_FRAME_MAX + UPLOAD_READ <= STAGING);

// One call per connection: what it is doing.
static struct task {
    struct conn *conn;
    struct rpc rpc;
    enum link_name link;
    uint32_t fid;
    uint64_t offset;
    char boot[512];
    size_t boot_n;
} tasks[GP_SLOTS];

// The one upload.
static struct {
    struct conn *conn;
    bool loader, ready, ended, paused, staging_done;
    uint32_t ctl;
    unsigned count, at;
    struct {
        char name[16];
        uint64_t size, sent;
        uint32_t fid;
    } file[FILES];
    struct rpc rpc;
    size_t fill;
    uint8_t staging[STAGING];
    uint8_t frames[GW_FRAME_MAX + 64]; // the connection's, while it uploads
} up;

static struct conn *alone_for; // who holds gate.alone for one of these

static void hold(struct conn *c)
{
    gate.alone = true;
    alone_for = c;
}

static void release(const struct conn *c)
{
    if (alone_for == c) {
        gate.alone = false;
        alone_for = nullptr;
    }
}

static void line_of(char *out, size_t cap, const uint8_t *text, size_t n)
{
    while (n && text[n - 1] == '\n')
        n--;
    n = n < cap - 1 ? n : cap - 1;
    memcpy(out, text, n);
    out[n] = '\0';
}

static void task_end(struct task *t)
{
    rpc_cancel(&t->rpc);
    if (t->fid)
        fid_clunk(&links[t->link], t->fid);
    t->fid = 0;
    t->conn = nullptr;
}

static void task_answer(struct task *t, enum gp_status status, const char *text)
{
    struct conn *c = t->conn;
    task_end(t);
    release(c);
    conn_final(c, status, text);
}

// A fid on the link for the task, walked to `path` by the batch begun.
static struct node_builder *task_walk(struct conn *c, struct task **out, enum link_name link,
                                      const char *path)
{
    struct task *t = &tasks[conn_index(c)];
    task_end(t);
    t->conn = c;
    t->link = link;
    t->offset = 0;
    *out = t;
    if (!links[link].up || !(t->fid = fid_new(&links[link])))
        return nullptr;
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, t->fid, path);
    return b;
}

// ---- status ----

static void esp_said(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct task *t = r->ctx;
    struct conn *c = t->conn;
    size_t n = 0;
    const uint8_t *text = result ? nullptr : read_result(reply, r->ops - 1, &n);
    static char esp[2048];
    n = n < sizeof esp ? n : sizeof esp;
    if (n)
        memcpy(esp, text, n);
    size_t boot_n = t->boot_n;
    static char boot[sizeof t->boot];
    memcpy(boot, t->boot, boot_n);
    task_end(t);
    conn_status(c, boot, boot_n, esp, n);
}

static void boot_said(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct task *t = r->ctx;
    struct conn *c = t->conn;
    size_t n = 0;
    const uint8_t *text = result ? nullptr : read_result(reply, r->ops - 1, &n);
    t->boot_n = n < sizeof t->boot ? n : sizeof t->boot;
    if (t->boot_n)
        memcpy(t->boot, text, t->boot_n);
    fid_clunk(&links[t->link], t->fid);
    t->fid = 0;
    if (links[LINK_ESP].up && (t->fid = fid_new(&links[LINK_ESP]))) {
        t->link = LINK_ESP;
        struct node_builder *b = rpc_build();
        node_build_walk(b, 0, t->fid, "status");
        node_build_read(b, t->fid, 0, 2048, 0);
        // It may be in the middle of verifying an update: soon or not at all.
        if (rpc_send(&t->rpc, LINK_ESP, gate_now() + CALL_WAIT, esp_said, t))
            return;
    }
    static char boot[sizeof t->boot];
    size_t boot_n = t->boot_n;
    memcpy(boot, t->boot, boot_n);
    task_end(t);
    conn_status(c, boot, boot_n, "", 0);
}

void update_status(struct conn *c)
{
    struct task *t;
    struct node_builder *b = task_walk(c, &t, LINK_LAUNCHER, "boot");
    if (b) {
        node_build_read(b, t->fid, 0, sizeof t->boot, 0);
        if (rpc_send(&t->rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, boot_said, t))
            return;
    }
    task_end(t);
    conn_status(c, "", 0, "", 0);
}

// ---- the launcher's operations ----

static void operated(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct task *t = r->ctx;
    if (result == NODE_ERROR_EXISTS) {
        task_answer(t, GP_BUSY, "another such operation is running");
        return;
    }
    if (result) {
        task_answer(t, GP_FAILED, "the launcher did not do it");
        return;
    }
    size_t n = 0;
    const uint8_t *data = read_result(reply, r->ops - 1, &n);
    char text[100];
    line_of(text, sizeof text, data, n);
    task_answer(t, !memcmp(text, "ok", 2) ? GP_OK : GP_FAILED, text);
}

static void operate(struct conn *c, const char *command)
{
    struct task *t;
    struct node_builder *b = task_walk(c, &t, LINK_LAUNCHER, "op");
    hold(c);
    if (b) {
        node_build_write(b, t->fid, 0, command, strlen(command), 0);
        node_build_read(b, t->fid, 0, 96, NODE_IO_FLAGS_WAIT);
        if (rpc_send(&t->rpc, LINK_LAUNCHER, gate_now() + SLOW, operated, t))
            return;
    }
    task_answer(t, GP_FAILED, "the launcher is not there");
}

// ---- the panic record ----

static void panic_next(struct task *t);

static void panic_read(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct task *t = r->ctx;
    struct conn *c = t->conn;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, r->ops - 1, &n);
    if (result || (!n && !t->offset)) {
        task_answer(t, GP_FAILED, result ? "the record cannot be read" : "there is none");
        return;
    }
    if (!t->offset && !conn_reply(c, GP_OK, ""))
        return;
    t->offset += n;
    if (!conn_record(c, n ? GW_DATA : GW_END, data, n))
        return;
    if (!n) {
        task_end(t);
        conn_last(c);
        conn_send(c);
        return;
    }
    conn_send(c);
}

static void panic_next(struct task *t)
{
    struct node_builder *b = rpc_build();
    node_build_read(b, t->fid, t->offset, 4096, 0);
    if (!rpc_send(&t->rpc, t->link, gate_now() + CALL_WAIT, panic_read, t))
        task_answer(t, GP_FAILED, "the launcher is not there");
}

static void panic_record(struct conn *c)
{
    struct task *t;
    struct node_builder *b = task_walk(c, &t, LINK_LAUNCHER, "panic");
    if (b) {
        node_build_read(b, t->fid, 0, 4096, 0);
        if (rpc_send(&t->rpc, LINK_LAUNCHER, gate_now() + CALL_WAIT, panic_read, t))
            return;
    }
    task_answer(t, GP_FAILED, "the launcher is not there");
}

void update_drained(struct conn *c)
{
    struct task *t = &tasks[conn_index(c)];
    // The record's next piece, once the last is on its way.
    if (t->conn == c && t->offset && !t->rpc.busy)
        panic_next(t);
}

// ---- trust ----

static void stored(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct task *t = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, r->ops - 1, &n);
    char said[64] = "unknown", text[160];
    if (!result)
        line_of(said, sizeof said, data, n);
    if (!strcmp(said, "persisted"))
        n = vx_snprintf(text, sizeof text, "done");
    else
        n = vx_snprintf(text, sizeof text, "done; in memory only, lost at reset (%s)", said);
    text[n < sizeof text ? n : sizeof text - 1] = '\0';
    task_answer(t, GP_OK, text);
}

void update_trust_written(struct conn *c)
{
    struct task *t;
    struct node_builder *b = task_walk(c, &t, LINK_LAUNCHER, "stored");
    hold(c);
    if (b) {
        node_build_read(b, t->fid, 0, 64, NODE_IO_FLAGS_WAIT);
        if (rpc_send(&t->rpc, LINK_LAUNCHER, gate_now() + SLOW, stored, t))
            return;
    }
    task_answer(t, GP_OK, "done; whether it is on the disk is not known");
}

// ---- uploads ----

static void upload_end(void)
{
    struct link *l = &links[LINK_ESP];
    struct conn *c = up.conn;
    rpc_cancel(&up.rpc);
    // The close of ctl abandons what is not finished.
    fid_clunk(l, up.ctl);
    for (unsigned i = 0; i < up.count; i++)
        fid_clunk(l, up.file[i].fid);
    up.ctl = 0;
    up.count = 0;
    up.conn = nullptr;
    release(c);
}

static void upload_answer(enum gp_status status, const char *text)
{
    struct conn *c = up.conn;
    upload_end();
    conn_final(c, status, text);
}

static const char *upload_op(void)
{
    return up.loader ? "update-loader" : "update";
}

// What esp called the failure.
static void reason_read(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, r->ops - 1, &n);
    char said[32] = "esp did not say why", text[64];
    if (!result && n)
        line_of(said, sizeof said, data, n);
    n = vx_snprintf(text, sizeof text, "%s: %s", upload_op(), said);
    text[n < sizeof text ? n : sizeof text - 1] = '\0';
    upload_answer(GP_FAILED, text);
}

static void upload_failed(void)
{
    struct node_builder *b = rpc_build();
    node_build_read(b, up.ctl, 0, 31, 0);
    if (!rpc_send(&up.rpc, LINK_ESP, gate_now() + SLOW, reason_read, nullptr))
        upload_answer(GP_FAILED, "esp is not there");
}

static void pump(void);

static void staged(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    if (result) {
        upload_failed();
        return;
    }
    upload_answer(GP_OK, up.loader ? "ok: the loader is replaced"
                                   : "ok: staged; reboot to try it");
}

static void wrote_piece(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    if (result) {
        upload_failed();
        return;
    }
    uint32_t n = reply->results.data[0].write->count;
    if (!n || n > up.fill || n > up.file[up.at].size - up.file[up.at].sent) {
        upload_answer(GP_FAILED, "esp took what it was not given");
        return;
    }
    up.file[up.at].sent += n;
    up.fill -= n;
    memmove(up.staging, up.staging + n, up.fill);
    if (up.paused && up.fill < PAUSE) {
        up.paused = false;
        conn_read_more(up.conn);
    }
    if (up.conn)
        pump();
}

static void pump(void)
{
    if (!up.conn || !up.ready || up.rpc.busy)
        return;
    while (up.at < up.count && up.file[up.at].sent == up.file[up.at].size)
        up.at++;
    struct node_builder *b;
    if (up.at == up.count) {
        if (up.fill) {
            upload_answer(GP_BAD, "more data than was declared");
        } else if (up.ended) {
            const char *last = up.loader ? "swap" : "stage";
            b = rpc_build();
            node_build_write(b, up.ctl, 0, last, strlen(last), 0);
            // Everything is read back and hashed: no deadline.
            if (!rpc_send(&up.rpc, LINK_ESP, 0, staged, nullptr))
                upload_answer(GP_FAILED, "esp is not there");
        }
        return;
    }
    uint64_t left = up.file[up.at].size - up.file[up.at].sent;
    size_t want = left < PIECE ? (size_t)left : PIECE;
    size_t n = up.fill < want ? up.fill : want;
    if (n < want) {
        if (up.ended)
            upload_answer(GP_BAD, "less data than was declared");
        return; // a whole piece, when it has come
    }
    b = rpc_build();
    node_build_write(b, up.file[up.at].fid, up.file[up.at].sent, up.staging, n, 0);
    if (!rpc_send(&up.rpc, LINK_ESP, gate_now() + SLOW, wrote_piece, nullptr))
        upload_answer(GP_FAILED, "esp is not there");
}

static void begun(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    if (result) {
        upload_failed();
        return;
    }
    up.ready = true;
    pump();
}

// "NAME=SIZE:SHA256", or "SIZE:SHA256": the size, and the name if there is one.
static bool file_word(const char *word, char name[16], uint64_t *size)
{
    size_t eq = 0, i = 0;
    while (word[eq] && word[eq] != '=')
        eq++;
    if (word[eq]) {
        if (!eq || eq >= 16)
            return false;
        memcpy(name, word, eq);
        name[eq] = '\0';
        i = eq + 1;
    }
    uint64_t v = 0;
    size_t digits = 0;
    for (; word[i] >= '0' && word[i] <= '9' && digits < 12; i++, digits++)
        v = v * 10 + (uint64_t)(word[i] - '0');
    *size = v;
    return digits && word[i] == ':';
}

static void upload(struct conn *c, bool loader, const struct gw_request *r)
{
    static char text[GW_REQUEST_MAX + 8];
    size_t n = vx_snprintf(text, sizeof text, "begin");
    up.conn = c;
    up.loader = loader;
    up.ready = up.ended = up.paused = false;
    up.count = up.at = 0;
    up.fill = 0;
    hold(c);
    bool ok = true;
    for (unsigned i = 1; i < r->count && ok; i++) {
        n += vx_snprintf(text + n, n < sizeof text ? sizeof text - n : 0, " %s", r->word[i]);
        // The files, in the order their data comes.
        char name[16] = "";
        uint64_t size = 0;
        const char *colon = r->word[i];
        while (*colon && *colon != ':')
            colon++;
        if (!*colon)
            continue; // tries=, mode=, build=, commit=
        ok = up.count < (loader ? 1u : FILES) && file_word(r->word[i], name, &size) &&
             (loader == !name[0]);
        if (!ok)
            break;
        memcpy(up.file[up.count].name, name, sizeof name);
        up.file[up.count].size = size;
        up.file[up.count].sent = 0;
        up.file[up.count++].fid = 0;
    }
    if (!ok || n >= sizeof text || !up.count) {
        upload_answer(GP_BAD, "the files are not as they should be");
        return;
    }
    struct link *l = &links[LINK_ESP];
    if (!l->up || !(up.ctl = fid_new(l))) {
        upload_answer(GP_FAILED, "esp is not there");
        return;
    }
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, up.ctl, loader ? "loader/ctl" : "slot/ctl");
    node_build_write(b, up.ctl, 0, text, n, 0);
    for (unsigned i = 0; i < up.count; i++) {
        // The builder keeps pointers into the path until the request is sent.
        static char paths[FILES][32];
        char *path = paths[i];
        memcpy(path, "loader/new", sizeof "loader/new");
        if (!loader) {
            size_t k = vx_snprintf(path, sizeof paths[0], "slot/new/%s", up.file[i].name);
            path[k < sizeof paths[0] ? k : sizeof paths[0] - 1] = '\0';
        }
        up.file[i].fid = fid_new(l);
        node_build_walk(b, 0, up.file[i].fid, path);
    }
    if (!rpc_send(&up.rpc, LINK_ESP, gate_now() + SLOW, begun, nullptr)) {
        upload_answer(GP_FAILED, "esp is not there");
        return;
    }
    // The request's words are done with: data records are larger than it was.
    conn_expect_data(c, up.frames, sizeof up.frames);
}

bool update_data(struct conn *c, const uint8_t *data, size_t n, bool end)
{
    if (up.conn != c || up.ended)
        return false;
    if (n > STAGING - up.fill) {
        upload_answer(GP_BAD, "more data than there is room for");
        return true;
    }
    if (n)
        memcpy(up.staging + up.fill, data, n);
    up.fill += n;
    up.ended = end;
    up.paused = up.fill >= PAUSE;
    pump();
    return true;
}

bool update_paused(const struct conn *c)
{
    return up.conn == c && up.paused;
}

size_t update_read_max(const struct conn *c, size_t otherwise)
{
    return up.conn == c ? UPLOAD_READ : otherwise;
}

void update_closed(struct conn *c)
{
    if (up.conn == c)
        upload_end();
    struct task *t = &tasks[conn_index(c)];
    if (t->conn == c)
        task_end(t);
    release(c);
}

void update_esp_gone(void)
{
    if (up.conn)
        upload_answer(GP_FAILED, "esp ended: the update is abandoned");
    for (unsigned i = 0; i < GP_SLOTS; i++) {
        struct task *t = &tasks[i];
        if (t->conn && t->link == LINK_ESP) {
            struct conn *c = t->conn;
            task_end(t);
            conn_status(c, t->boot, t->boot_n, "", 0);
        }
    }
}

// ---- the request ----

bool update_request(struct conn *c, enum gc_op op, const struct gw_request *r)
{
    bool ours = op == GC_OP_COMMIT || op == GC_OP_ROLLBACK || op == GC_OP_REBOOT ||
                op == GC_OP_UPDATE || op == GC_OP_UPDATE_LOADER || op == GC_OP_PANIC_RECORD;
    if (!ours)
        return false;
    if (op == GC_OP_PANIC_RECORD) {
        panic_record(c);
        return true;
    }
    if (gate.alone) {
        conn_final(c, GP_BUSY, "another such operation is running");
        return true;
    }
    char command[96];
    size_t n = 0;
    if (op == GC_OP_COMMIT) {
        n = vx_snprintf(command, sizeof command, "commit %s", r->word[1]);
    } else if (op == GC_OP_ROLLBACK) {
        n = vx_snprintf(command, sizeof command, "rollback");
    } else if (op == GC_OP_REBOOT) {
        if (r->count == 1)
            n = vx_snprintf(command, sizeof command, "reboot");
        else if (r->count == 3 && !strcmp(r->word[1], "other"))
            n = vx_snprintf(command, sizeof command, "reboot other %s", r->word[2]);
        else {
            conn_final(c, GP_BAD, "reboot [other N]");
            return true;
        }
    } else {
        upload(c, op == GC_OP_UPDATE_LOADER, r);
        return true;
    }
    if (n >= 48) { // what the launcher takes
        conn_final(c, GP_BAD, "an argument is too long");
        return true;
    }
    operate(c, command);
    return true;
}
