// SPDX-License-Identifier: BSD-2-Clause
// Sessions, fids and batches (system §4.2). A batch runs its operations on the
// request's views; one that has to wait takes a copy of what is left of it, and
// goes on from there when its source is ready.
#include "internal.h"
#include <node/bulk.h>

// A full read or write, and a full page of entries, fit in one message.
static_assert(NODE_MAX_IO + 1024 <= WIRE_MAX);
static_assert(NODE_MAX_PAGE + 1024 <= WIRE_MAX);

// What an operation gave: NODE_OK, a node_error, or this.
#define HELD (-1)

struct block {
    struct block *next;
    uint64_t pad; // to 16
};

struct nodetree_batch {
    struct nodetree_session *session;
    struct node_batch_responder responder;
    const struct node_op *ops;
    uint32_t count, next;
    uint32_t base; // the index in the request of ops[0]
    struct node_outcome result[NODE_MAX_OPS];
    uint32_t results;
    struct block *blocks; // what the results point into
    size_t used, room;    // bytes of the reply
    struct handle handle;
    uint8_t *copy; // of the operations left, once held
    bool held;
    struct nodetree_batch *next_held;
    void *record; // the carriage's, while it has the call
    // While it waits for a source:
    struct nodetree_source *waiting;
    struct nodetree_batch *next_waiting;
    struct treenode *node;
    uint32_t fid;
    uint64_t generation;
    uint64_t stamp; // when it was taken, for a directory that is fetched
    // While it waits for a capability:
    uint64_t ticket;
    bool continue_there;
    // A bulk ring's entry, run as a batch of this one operation, answered to
    // the ring and not to a call.
    bool entry;
    struct nodetree_bulk *ring; // null: its ring is gone
    uint64_t tag, at;           // the client's, and where in the data area
    uint32_t moved;
    struct node_op own;
    union {
        struct node_op_read read;
        struct node_op_write write;
    } arg;
};

// ---- the reply being built ----

static void *keep(struct nodetree_batch *b, size_t size)
{
    struct block *k = node_alloc(b->session->tree, sizeof *k + size);
    if (!k)
        return nullptr;
    k->next = b->blocks;
    b->blocks = k;
    return k + 1;
}

// Lets go of the block kept last.
static void unkeep(struct nodetree_batch *b)
{
    struct block *k = b->blocks;
    b->blocks = k->next;
    node_free(b->session->tree, k);
}

static void *keep_copy(struct nodetree_batch *b, const void *from, size_t size)
{
    void *p = keep(b, size);
    if (p && size)
        memcpy(p, from, size);
    return p;
}

// Whether the reply has room for `bytes` more.
static bool fits(const struct nodetree_batch *b, size_t bytes)
{
    return bytes <= b->room - b->used;
}

// The bytes an outcome with a case of `size` bytes and nothing further takes.
static size_t outcome_size(size_t size)
{
    return sizeof(struct node_outcome) + ((size + 7) & ~(size_t)7);
}

// Adds the result of the current operation. The room for it has been checked.
static int push(struct nodetree_batch *b, uint64_t tag, const void *body)
{
    struct node_outcome o = {.tag = tag, .body = body};
    b->used += wire_body_size(&node_outcome_type, &o);
    b->result[b->results++] = o;
    return NODE_OK;
}

static int push_case(struct nodetree_batch *b, uint64_t tag, const void *value, size_t size)
{
    const void *body = keep_copy(b, value, size);
    return body ? push(b, tag, body) : NODE_ERROR_NO_SPACE;
}

// ---- fids ----

static struct fid *find(struct nodetree_session *s, uint32_t id)
{
    for (uint32_t i = 0; i < s->fids; i++) {
        if (s->fid[i].node && s->fid[i].id == id)
            return &s->fid[i];
    }
    return nullptr;
}

// The fid an operation names, and its node still in the tree.
static int use(struct nodetree_session *s, uint32_t id, struct fid **out)
{
    *out = find(s, id);
    if (!*out)
        return NODE_ERROR_INVALID;
    if (!(*out)->node->detached)
        return NODE_OK;
    return (*out)->node->disconnected ? NODE_ERROR_DISCONNECTED : NODE_ERROR_NOT_FOUND;
}

// May walk or create bind `to`, starting at `from`? Fid 0 stays the root, and a
// bound fid is only ever rebound by the operation that starts at it. Makes room
// for it, so that bind cannot fail.
static int reserve(struct nodetree_session *s, uint32_t to, uint32_t from)
{
    if (find(s, to))
        return to == from && to ? NODE_OK : NODE_ERROR_INVALID;
    for (uint32_t i = 0; i < s->fids; i++) {
        if (!s->fid[i].node)
            return NODE_OK;
    }
    if (s->fids == NODETREE_MAX_FIDS)
        return NODE_ERROR_NO_SPACE;
    if (s->fids == s->fid_capacity) {
        uint32_t more = s->fid_capacity ? s->fid_capacity * 2 : 8;
        struct fid *table = node_alloc(s->tree, more * sizeof *table);
        if (!table)
            return NODE_ERROR_NO_SPACE;
        if (s->fids)
            memcpy(table, s->fid, s->fids * sizeof *table);
        node_free(s->tree, s->fid);
        s->fid = table;
        s->fid_capacity = more;
    }
    s->fid[s->fids++] = (struct fid){};
    return NODE_OK;
}

// Lets the fid's ring go. Entries still held find no ring and end silently.
static void unring(struct nodetree *t, struct fid *f)
{
    struct nodetree_bulk *k = f->bulk;
    if (!k)
        return;
    f->bulk = nullptr;
    for (struct nodetree_batch *b = t->held; b; b = b->next_held) {
        if (b->ring == k)
            b->ring = nullptr;
    }
    k->gone(k);
}

static void release(struct fid *f)
{
    struct treenode *n = f->node;
    unring(n->tree, f);
    node_unwatch(f);
    if (f->opened)
        n->ops->close(n->ctx, f->open);
    // A call held on this binding ends.
    if (n->source->head)
        nodetree_ready(n->tree, n->source);
    *f = (struct fid){};
    node_unref(n);
}

// After reserve.
static void bind(struct nodetree_session *s, uint32_t id, struct treenode *n, uint32_t rights)
{
    struct fid *f = find(s, id);
    n->refs++; // before the old one goes: it may be the same
    if (f)
        release(f);
    for (f = s->fid; f->node; f++)
        ;
    *f = (struct fid){
        .id = id, .rights = rights, .node = n, .generation = ++s->tree->next_generation};
}

// ---- operations ----

static struct node_qid qid_of(const struct treenode *n)
{
    enum node_kind kind = node_is_dir(n)            ? NODE_KIND_DIRECTORY
                          : n->type == TYPE_SERVICE ? NODE_KIND_SERVICE
                                                    : NODE_KIND_FILE;
    return (struct node_qid){n->path, n->version, kind};
}

static uint64_t size_of(const struct treenode *n)
{
    switch (n->type) {
    case TYPE_BYTES:
        return n->bytes.size;
    case TYPE_MEMORY:
        return n->memory.size;
    case TYPE_FILE:
        return n->ops->size ? n->ops->size(n->ctx) : 0;
    default:
        return 0;
    }
}

static int wait_on(struct nodetree_batch *b, struct treenode *n, const struct fid *f);

// A fetched directory, brought up to date for this call: 0, HELD, or an error.
static int fetch(struct nodetree_batch *b, struct treenode *dir, const struct fid *f)
{
    if (!dir->fill)
        return NODE_OK;
    enum node_error e = dir->fill(dir->ctx, dir, b->stamp);
    return e == NODETREE_PENDING ? wait_on(b, dir, f) : e;
}

static void refresh(struct treenode *n)
{
    if (n->type == TYPE_DIR && !n->area_root && n->refresh)
        n->refresh(n->ctx, n);
}

static int do_walk(struct nodetree_batch *b, const struct node_op_walk *op)
{
    struct nodetree_session *s = b->session;
    struct fid *f;
    int e = use(s, op->from, &f);
    if (e)
        return e;
    if (op->names.count > NODE_MAX_NAMES)
        return NODE_ERROR_TOO_MANY_NAMES;
    if ((e = reserve(s, op->to, op->from)))
        return e;
    f = find(s, op->from); // the table may have moved
    uint32_t count = (uint32_t)op->names.count, rights = f->rights;
    if (!fits(b, outcome_size(sizeof(struct node_outcome_walk)) + count * sizeof(struct node_qid)))
        return NODE_ERROR_INVALID;
    struct node_qid *qids = keep(b, count * sizeof *qids);
    if (!qids)
        return NODE_ERROR_NO_SPACE;
    struct treenode *n = f->node;
    for (uint32_t i = 0; i < count; i++) {
        const struct wire_string *name = &op->names.data[i];
        if (!node_name_ok(name->data, name->count))
            return NODE_ERROR_BAD_NAME;
        if (!node_is_dir(n))
            return NODE_ERROR_NOT_DIRECTORY;
        refresh(n);
        if ((e = fetch(b, n, f))) {
            if (e == HELD && !b->entry)
                unkeep(b); // the qids: the walk is done again
            return e;
        }
        struct treenode *next = node_child(n, name->data, name->count);
        if (!next) // past a mount point the client walks in the other tree
            return n->type == TYPE_MOUNT ? NODE_ERROR_CROSS_DEVICE : NODE_ERROR_NOT_FOUND;
        n = next;
        rights &= n->mask;
        qids[i] = qid_of(n);
    }
    if (op->to != op->from || count)
        bind(s, op->to, n, rights);
    struct node_outcome_walk out = {{count, qids}};
    return push_case(b, NODE_OUTCOME_WALK, &out, sizeof out);
}

union attribute_value {
    struct node_value_integer integer;
    struct node_value_boolean boolean;
    struct node_value_text text;
    struct node_value_data data;
};

// The attribute as the wire has it, pointing at name (its value's bytes follow
// it) and at *value.
static struct node_attribute attribute_of(const struct attribute *a, const char *name,
                                          union attribute_value *value)
{
    const char *bytes = name + a->name_size;
    if (a->tag == NODE_VALUE_INTEGER)
        value->integer.value = a->integer;
    else if (a->tag == NODE_VALUE_BOOLEAN)
        value->boolean.value = a->integer != 0;
    else if (a->tag == NODE_VALUE_TEXT)
        value->text.value = (struct wire_string){a->size, bytes};
    else
        value->data.value = (struct wire_bytes){a->size, (const uint8_t *)bytes};
    return (struct node_attribute){.name = {a->name_size, name},
                                   .value = {.tag = a->tag, .body = value}};
}

// A node's stat with the fields asked for, its strings kept with the batch. It
// takes at most `limit` bytes of the reply: an attribute that does not fit is
// left out, so that no node can fail a stat or a readdir by what it carries.
static bool describe(struct nodetree_batch *b, const struct treenode *n, uint32_t fields,
                     size_t limit, struct node_stat *out)
{
    *out = (struct node_stat){.qid = qid_of(n), .name = {0, ""}, .attributes = {0, nullptr}};
    if (fields & NODE_FIELDS_SIZE)
        out->size = size_of(n);
    if (fields & NODE_FIELDS_MTIME)
        out->mtime = n->mtime;
    if (fields & NODE_FIELDS_NAME) {
        const char *name = keep_copy(b, n->name, n->name_size);
        if (!name)
            return false;
        out->name = (struct wire_string){n->name_size, name};
    }
    if (!(fields & NODE_FIELDS_ATTRIBUTES) || !n->attributes)
        return true;
    size_t used = wire_body_size(&node_stat_type, out);
    struct node_attribute *list = keep(b, n->attributes * sizeof *list);
    if (!list)
        return false;
    uint32_t count = 0;
    for (uint32_t i = 0; i < n->attributes; i++) {
        const struct attribute *a = &n->attribute[i];
        // Sized where it lies, before anything is made for it.
        union attribute_value sized;
        const struct node_attribute item = attribute_of(a, a->name, &sized);
        size_t size = wire_body_size(&node_attribute_type, &item);
        if (used > limit || size > limit - used)
            continue;
        // The name and the bytes of the value are one block.
        char *held = keep_copy(b, a->name, (size_t)a->name_size + a->size);
        union attribute_value *value = keep(b, sizeof *value);
        if (!held || !value)
            return false;
        list[count++] = attribute_of(a, held, value);
        used += size;
    }
    out->attributes = (struct node_attribute_vector){count, list};
    return true;
}

static int do_stat(struct nodetree_batch *b, const struct node_op_stat *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct node_outcome_stat out;
    size_t room = b->room - b->used;
    size_t limit = room > sizeof(struct node_outcome) ? room - sizeof(struct node_outcome) : 0;
    if (!describe(b, f->node, op->fields, limit, &out.stat))
        return NODE_ERROR_NO_SPACE;
    if (!fits(b, sizeof(struct node_outcome) + wire_body_size(&node_outcome_stat_type, &out)))
        return NODE_ERROR_INVALID;
    return push_case(b, NODE_OUTCOME_STAT, &out, sizeof out);
}

static int do_readdir(struct nodetree_batch *b, const struct node_op_readdir *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *dir = f->node;
    if (!node_is_dir(dir))
        return NODE_ERROR_NOT_DIRECTORY;
    if (!(f->rights & NODE_RIGHTS_READ))
        return NODE_ERROR_DENIED;
    size_t whole = outcome_size(sizeof(struct node_outcome_readdir));
    if (!op->max || !fits(b, whole))
        return NODE_ERROR_INVALID;
    refresh(dir);
    if (!op->cursor && (e = fetch(b, dir, f)))
        return e;
    uint32_t max = op->max < NODE_MAX_PAGE_ENTRIES ? op->max : NODE_MAX_PAGE_ENTRIES;
    uint32_t at = node_after(dir, op->cursor), count = 0;
    if (max > dir->count - at)
        max = dir->count - at;
    struct node_stat *entries = keep(b, max * sizeof *entries);
    if (!entries)
        return NODE_ERROR_NO_SPACE;
    size_t page = 0;
    // The same for every entry: what one that is alone on its page has.
    size_t limit = b->room - b->used - whole;
    if (limit > NODE_MAX_PAGE)
        limit = NODE_MAX_PAGE;
    for (; count < max; count++) {
        struct node_stat *entry = &entries[count];
        if (!describe(b, dir->child[at + count], op->fields, limit, entry))
            return NODE_ERROR_NO_SPACE;
        size_t size = wire_body_size(&node_stat_type, entry);
        if (page + size > NODE_MAX_PAGE || !fits(b, whole + page + size))
            break;
        page += size;
    }
    bool done = at + count == dir->count;
    if (!count && !done)
        return NODE_ERROR_INVALID; // not even one entry fits
    struct node_outcome_readdir out = {{count, entries}, done};
    return push_case(b, NODE_OUTCOME_READDIR, &out, sizeof out);
}

struct nodetree_text {
    struct nodetree *tree;
    char *data;
    size_t size, capacity;
    bool failed;
};

void nodetree_text_add(struct nodetree_text *out, const char *bytes, size_t n)
{
    if (out->failed || !n)
        return;
    if (n > NODETREE_MAX_TEXT - out->size) {
        out->failed = true;
        return;
    }
    if (out->size + n > out->capacity) {
        size_t capacity = out->capacity ? out->capacity : 128;
        while (capacity < out->size + n)
            capacity *= 2;
        char *data = node_alloc(out->tree, capacity);
        if (!data) {
            out->failed = true;
            return;
        }
        if (out->size)
            memcpy(data, out->data, out->size);
        node_free(out->tree, out->data);
        out->data = data;
        out->capacity = capacity;
    }
    memcpy(out->data + out->size, bytes, n);
    out->size += n;
}

static void text_out(void *ctx, const char *text, size_t n)
{
    nodetree_text_add(ctx, text, n);
}

void nodetree_printf(struct nodetree_text *out, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vx_format(text_out, out, fmt, ap);
    va_end(ap);
}

// The state of a fid on a file that keeps one per open.
static int opened(struct fid *f)
{
    struct treenode *n = f->node;
    if (f->opened || !n->ops->open)
        return NODE_OK;
    int e = n->ops->open(n->ctx, &f->open);
    f->opened = !e;
    return e;
}

// Holds the batch until n's source is ready, for the operation on fid f.
static int wait_on(struct nodetree_batch *b, struct treenode *n, const struct fid *f)
{
    b->node = n;
    b->node->refs++;
    b->fid = f->id;
    b->generation = f->generation;
    return HELD;
}

// Holds the batch until its current operation's file may have something.
static int wait_for(struct nodetree_batch *b, const struct fid *f)
{
    return wait_on(b, f->node, f);
}

static int give(struct nodetree_batch *b, const uint8_t *data, uint32_t count)
{
    if (b->entry) { // into the client's data area
        if (count)
            memcpy(b->ring->data + b->at, data, count);
        b->moved = count;
        return NODE_OK;
    }
    struct node_outcome_read out = {{count, data}};
    return push_case(b, NODE_OUTCOME_READ, &out, sizeof out);
}

// The part of `size` bytes at offset, at most max.
static uint32_t within(uint64_t size, uint64_t offset, uint32_t max)
{
    if (offset >= size)
        return 0;
    return size - offset < max ? (uint32_t)(size - offset) : max;
}

static bool room_to_read(const struct nodetree_batch *b, uint32_t count)
{
    return b->entry ||
           fits(b, outcome_size(sizeof(struct node_outcome_read)) + (((size_t)count + 7) & ~7ull));
}

static int give_part(struct nodetree_batch *b, const uint8_t *data, uint64_t size, uint64_t offset,
                     uint32_t max)
{
    uint32_t count = within(size, offset, max);
    if (!room_to_read(b, count))
        return NODE_ERROR_INVALID;
    if (b->entry)
        return give(b, count ? data + offset : nullptr, count);
    const uint8_t *held = keep_copy(b, count ? data + offset : nullptr, count);
    return held ? give(b, held, count) : NODE_ERROR_NO_SPACE;
}

static int read_callbacks(struct nodetree_batch *b, struct fid *f, const struct node_op_read *op,
                          uint32_t max)
{
    struct treenode *n = f->node;
    bool pure = op->flags & NODE_IO_FLAGS_PURE;
    if (!n->ops->read)
        return NODE_ERROR_UNSUPPORTED;
    if (pure && !n->ops->pure)
        max = 0;
    else if (n->ops->size && !n->ops->size_hint)
        max = within(n->ops->size(n->ctx), op->offset, max);
    if (!room_to_read(b, max))
        return NODE_ERROR_INVALID; // before a read that may take something
    uint8_t *data = b->entry ? b->ring->scratch : keep(b, max);
    if (!data)
        return NODE_ERROR_NO_SPACE;
    if ((pure && !n->ops->pure) || (n->ops->size && !n->ops->size_hint && !max))
        return give(b, data, 0);
    int e = opened(f);
    if (e)
        return e;
    uint32_t count = 0;
    e = n->ops->read(n->ctx, f->open, op->offset, data, max, &count);
    if (e == NODE_ERROR_WOULD_BLOCK || e == NODETREE_PENDING) {
        // A pure read is not held for something to happen, only for what is
        // being fetched from elsewhere.
        if (pure && e != NODETREE_PENDING)
            return give(b, data, 0);
        if (e != NODETREE_PENDING && !(op->flags & NODE_IO_FLAGS_WAIT))
            return e;
        // Each try makes its own: a held read keeps none.
        if (!b->entry)
            unkeep(b);
        return wait_for(b, f);
    }
    return e ? e : give(b, data, count < max ? count : max);
}

static int do_read(struct nodetree_batch *b, const struct node_op_read *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (node_is_dir(n))
        return NODE_ERROR_IS_DIRECTORY;
    if (n->type == TYPE_SERVICE)
        return NODE_ERROR_UNSUPPORTED;
    if (!(f->rights & NODE_RIGHTS_READ))
        return NODE_ERROR_DENIED;
    uint32_t most = b->entry ? NODE_BULK_IO : NODE_MAX_IO;
    uint32_t max = op->max < most ? op->max : most;
    switch (n->type) {
    case TYPE_BYTES:
        return give_part(b, n->bytes.data, n->bytes.size, op->offset, max);
    case TYPE_MEMORY:
        if (!n->memory.data)
            return NODE_ERROR_UNSUPPORTED;
        return give_part(b, n->memory.data, n->memory.size, op->offset, max);
    case TYPE_TEXT: {
        if (!n->text.render)
            return NODE_ERROR_UNSUPPORTED;
        struct nodetree_text text = {.tree = b->session->tree};
        n->text.render(n->ctx, &text);
        e = text.failed ? NODE_ERROR_NO_SPACE
                        : give_part(b, (const uint8_t *)text.data, text.size, op->offset, max);
        node_free(text.tree, text.data);
        return e;
    }
    default:
        return read_callbacks(b, f, op, max);
    }
}

static int wrote(struct nodetree_batch *b, uint32_t count)
{
    if (b->entry) {
        b->moved = count;
        return NODE_OK;
    }
    struct node_outcome_write out = {count};
    return push_case(b, NODE_OUTCOME_WRITE, &out, sizeof out);
}

// One command a write: one trailing newline is not part of it.
static int command(struct treenode *n, const struct wire_bytes *data)
{
    const char *text = (const char *)data->data;
    size_t size = data->count;
    if (size && text[size - 1] == '\n')
        size--;
    if (!size || strnlen(text, size) != size)
        return NODE_ERROR_INVALID;
    for (size_t i = 0; i < size; i++) {
        if (text[i] == '\n')
            return NODE_ERROR_INVALID;
    }
    return n->text.command(n->ctx, text, size);
}

static int do_write(struct nodetree_batch *b, const struct node_op_write *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (node_is_dir(n))
        return NODE_ERROR_IS_DIRECTORY;
    if (n->type == TYPE_SERVICE)
        return NODE_ERROR_UNSUPPORTED;
    if (!(f->rights & NODE_RIGHTS_WRITE))
        return NODE_ERROR_DENIED;
    if (!b->entry &&
        (op->data.count > NODE_MAX_IO || !fits(b, outcome_size(sizeof(struct node_outcome_write)))))
        return NODE_ERROR_INVALID;
    uint32_t size = (uint32_t)op->data.count;
    uint64_t end = op->offset + size;
    switch (n->type) {
    case TYPE_BYTES:
        if (!n->bytes.limit)
            return NODE_ERROR_UNSUPPORTED;
        if (!size)
            return wrote(b, 0);
        if (end < op->offset)
            return NODE_ERROR_NO_SPACE;
        if ((e = node_resize_bytes(n, end)))
            return e;
        if (op->offset > n->bytes.size)
            memset(n->bytes.data + n->bytes.size, 0, op->offset - n->bytes.size);
        memcpy(n->bytes.data + op->offset, op->data.data, size);
        if (end > n->bytes.size)
            n->bytes.size = end;
        node_modified(n);
        return wrote(b, size);
    case TYPE_MEMORY: {
        struct nodetree_memory *m = &n->memory;
        if ((!m->writable && !m->growable) || !m->data)
            return NODE_ERROR_UNSUPPORTED;
        if (!size)
            return wrote(b, 0);
        if (end < op->offset || end > (m->growable ? m->capacity : m->size))
            return NODE_ERROR_NO_SPACE;
        if (op->offset > m->size)
            memset(m->data + m->size, 0, op->offset - m->size);
        memcpy(m->data + op->offset, op->data.data, size);
        if (end > m->size)
            m->size = end;
        node_modified(n);
        return wrote(b, size);
    }
    case TYPE_TEXT:
        if (!n->text.command)
            return NODE_ERROR_UNSUPPORTED;
        e = command(n, &op->data);
        return e ? e : wrote(b, size);
    default: {
        if (!n->ops->write)
            return NODE_ERROR_UNSUPPORTED;
        if ((e = opened(f)))
            return e;
        uint32_t count = 0;
        e = n->ops->write(n->ctx, f->open, op->offset, op->data.data, size, &count);
        if (e == NODETREE_PENDING)
            return wait_for(b, f);
        if (e == NODE_ERROR_WOULD_BLOCK)
            return op->flags & NODE_IO_FLAGS_WAIT ? wait_for(b, f) : e;
        return e ? e : wrote(b, count < size ? count : size);
    }
    }
}

static int do_create(struct nodetree_batch *b, const struct node_op_create *op)
{
    struct nodetree_session *s = b->session;
    struct fid *f;
    int e = use(s, op->dir, &f);
    if (e)
        return e;
    if (!node_is_dir(f->node))
        return NODE_ERROR_NOT_DIRECTORY;
    if (!(f->rights & NODE_RIGHTS_CREATE))
        return NODE_ERROR_DENIED;
    if (!node_name_ok(op->name.data, op->name.count))
        return NODE_ERROR_BAD_NAME;
    if (op->kind == NODE_KIND_SERVICE)
        return NODE_ERROR_UNSUPPORTED;
    if ((e = reserve(s, op->to, op->dir)))
        return e;
    if (!fits(b, outcome_size(sizeof(struct node_outcome_create))))
        return NODE_ERROR_INVALID;
    f = find(s, op->dir);
    struct treenode *dir = f->node;
    refresh(dir);
    bool directory = op->kind == NODE_KIND_DIRECTORY;
    struct treenode *n = node_child(dir, op->name.data, op->name.count);
    if (n) {
        if (op->exclusive)
            return NODE_ERROR_EXISTS;
        if (node_is_dir(n) != directory)
            return node_is_dir(n) ? NODE_ERROR_IS_DIRECTORY : NODE_ERROR_NOT_DIRECTORY;
    } else {
        struct area *area = dir->area;
        if (!area)
            return NODE_ERROR_DENIED;
        if (dir->depth + 1 > area->max_depth || area->nodes >= area->max_nodes)
            return NODE_ERROR_NO_SPACE;
        n = node_new(dir, op->name.data, op->name.count, directory ? TYPE_DIR : TYPE_BYTES);
        if (!n)
            return NODE_ERROR_NO_SPACE;
        n->area = area;
        n->owned = true;
        n->depth = dir->depth + 1;
        if (!directory)
            n->bytes.limit = area->max_file;
        area->nodes++;
    }
    struct node_outcome_create out = {qid_of(n)};
    bind(s, op->to, n, f->rights & n->mask);
    return push_case(b, NODE_OUTCOME_CREATE, &out, sizeof out);
}

static int do_remove(struct nodetree_batch *b, const struct node_op_remove *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    bool posted = n->poster == b->session; // only the poster withdraws a post
    if (!(f->rights & NODE_RIGHTS_REMOVE) || !(n->owned || posted))
        return NODE_ERROR_DENIED;
    if (n->count)
        return NODE_ERROR_NOT_EMPTY;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    node_detach(n);
    return push(b, NODE_OUTCOME_REMOVE, nullptr);
}

static int do_rename(struct nodetree_batch *b, const struct node_op_rename *op)
{
    struct fid *f, *to;
    int e = use(b->session, op->fid, &f);
    if (!e)
        e = use(b->session, op->newdir, &to);
    if (e)
        return e;
    if (!(f->rights & NODE_RIGHTS_REMOVE) || !(to->rights & NODE_RIGHTS_CREATE) || !f->node->owned)
        return NODE_ERROR_DENIED;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    e = node_move(f->node, to->node, op->name.data, op->name.count, op->replace,
                  to->rights & NODE_RIGHTS_REMOVE);
    return e ? e : push(b, NODE_OUTCOME_RENAME, nullptr);
}

// Whether a file can be set to this size, with the room for it made.
static int can_resize(struct treenode *n, uint64_t size)
{
    switch (n->type) {
    case TYPE_BYTES:
        if (!n->bytes.limit)
            return NODE_ERROR_UNSUPPORTED;
        return node_resize_bytes(n, size);
    case TYPE_MEMORY:
        if (n->memory.growable && n->memory.data)
            return size > n->memory.capacity ? NODE_ERROR_NO_SPACE : NODE_OK;
        return n->memory.writable && size == n->memory.size ? NODE_OK : NODE_ERROR_UNSUPPORTED;
    // A file without a length takes the truncation of an open for writing.
    case TYPE_TEXT:
        return !size && n->text.command ? NODE_OK : NODE_ERROR_UNSUPPORTED;
    case TYPE_FILE:
        return !size && n->ops->write ? NODE_OK : NODE_ERROR_UNSUPPORTED;
    case TYPE_SERVICE:
        return NODE_ERROR_UNSUPPORTED;
    default:
        return NODE_ERROR_IS_DIRECTORY;
    }
}

// After can_resize.
static void resize(struct treenode *n, uint64_t size)
{
    if (n->type == TYPE_BYTES && size != n->bytes.size) {
        if (size > n->bytes.size)
            memset(n->bytes.data + n->bytes.size, 0, size - n->bytes.size);
        n->bytes.size = size;
    } else if (n->type == TYPE_MEMORY && size != n->memory.size) {
        if (size > n->memory.size)
            memset(n->memory.data + n->memory.size, 0, size - n->memory.size);
        n->memory.size = size;
    } else {
        return;
    }
    node_modified(n);
}

static int do_setstat(struct nodetree_batch *b, const struct node_op_setstat *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (!(f->rights & NODE_RIGHTS_WRITE))
        return NODE_ERROR_DENIED;
    // A rename changes the parent too, and needs create there as `rename` does.
    // Walking only drops rights, so a fid with create came through a parent
    // with it; the session's root has a parent the session was not handed.
    if (op->name.data && (!(f->rights & NODE_RIGHTS_REMOVE) || !n->owned ||
                          !(f->rights & NODE_RIGHTS_CREATE) || n == find(b->session, 0)->node))
        return NODE_ERROR_DENIED;
    if (op->mtime && !n->owned)
        return NODE_ERROR_DENIED;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    if (op->size && (e = can_resize(n, *op->size)))
        return e;
    // The rename is the last thing that can fail.
    if (op->name.data && (e = node_move(n, n->parent, op->name.data, op->name.count, false, false)))
        return e;
    if (op->size)
        resize(n, *op->size);
    if (op->mtime) {
        n->mtime = *op->mtime;
        uint64_t seq = ++n->tree->seq;
        node_notify(n, seq, NODE_CHANGE_KIND_MODIFIED, "", 0);
    }
    return push(b, NODE_OUTCOME_SETSTAT, nullptr);
}

static int do_setattr(struct nodetree_batch *b, const struct node_op_setattr *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (!(f->rights & NODE_RIGHTS_WRITE) || !n->owned)
        return NODE_ERROR_DENIED;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    e = node_put_attribute(n, op->name.data, op->name.count, &op->value, n->area->max_file);
    if (e)
        return e;
    node_modified(n);
    return push(b, NODE_OUTCOME_SETATTR, nullptr);
}

static int do_delattr(struct nodetree_batch *b, const struct node_op_delattr *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (!(f->rights & NODE_RIGHTS_WRITE) || !n->owned)
        return NODE_ERROR_DENIED;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    if ((e = node_drop_attribute(n, op->name.data, op->name.count)))
        return e;
    node_modified(n);
    return push(b, NODE_OUTCOME_DELATTR, nullptr);
}

static int do_sync(struct nodetree_batch *b, const struct node_op_sync *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (!fits(b, outcome_size(0)))
        return NODE_ERROR_INVALID;
    if (n->type == TYPE_FILE && n->ops->sync && (e = n->ops->sync(n->ctx)))
        return e;
    return push(b, NODE_OUTCOME_SYNC, nullptr);
}

static int do_watch(struct nodetree_batch *b, const struct node_op_watch *op)
{
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    if (!(f->rights & NODE_RIGHTS_READ))
        return NODE_ERROR_DENIED;
    // What is elsewhere tells of no change.
    if (f->node->fill || (f->node->type == TYPE_FILE && f->node->ops->size_hint))
        return NODE_ERROR_UNSUPPORTED;
    if (!fits(b, outcome_size(sizeof(struct node_outcome_watch))))
        return NODE_ERROR_INVALID;
    struct node_outcome_watch out;
    if ((e = node_watch(b->session, f, op->since, &out.seq)))
        return e;
    return push_case(b, NODE_OUTCOME_WATCH, &out, sizeof out);
}

// ---- export ----

// The node's path from the root, kept with the batch.
static char *path_of(struct nodetree_batch *b, const struct treenode *n)
{
    size_t size = 0;
    for (const struct treenode *at = n; at->parent; at = at->parent)
        size += 1 + (size_t)at->name_size;
    if (!size)
        size = 1;
    char *path = keep(b, size + 1);
    if (!path)
        return nullptr;
    path[0] = '/';
    size_t end = size;
    for (const struct treenode *at = n; at->parent; at = at->parent) {
        end -= at->name_size;
        memcpy(path + end, at->name, at->name_size);
        path[--end] = '/';
    }
    return path;
}

// The capability in b->handle goes with its result, or not at all.
static int exported(struct nodetree_batch *b)
{
    struct node_outcome_export out = {b->continue_there};
    int e = push_case(b, NODE_OUTCOME_EXPORT, &out, sizeof out);
    if (e && b->handle.value)
        vx_close(&b->handle);
    return e;
}

static int mint_error(enum vx_status status)
{
    return status == VX_NO_MEMORY || status == VX_LIMIT ? NODE_ERROR_NO_SPACE : NODE_ERROR_IO;
}

static int do_export(struct nodetree_batch *b, const struct node_op_export *op)
{
    struct nodetree *t = b->session->tree;
    struct fid *f;
    int e = use(b->session, op->fid, &f);
    if (e)
        return e;
    struct treenode *n = f->node;
    if (b->handle.value || !fits(b, outcome_size(sizeof(struct node_outcome_export))))
        return NODE_ERROR_INVALID; // a reply carries one capability
    bool connect = n->type == TYPE_SERVICE || n->type == TYPE_MOUNT;
    if (n->type == TYPE_SERVICE && !(f->rights & NODE_RIGHTS_ATTACH))
        return NODE_ERROR_DENIED;
    if (!connect && !t->config.minter.mint)
        return NODE_ERROR_UNSUPPORTED;
    b->continue_there = n->type == TYPE_MOUNT;
    b->ticket = ++t->next_ticket;
    struct handle h = {};
    enum vx_status status;
    if (connect) {
        status = n->connect(n->ctx, f->rights, b->ticket, &h);
    } else {
        const char *path = path_of(b, n);
        if (!path)
            return NODE_ERROR_NO_SPACE;
        status = t->config.minter.mint(t->config.minter.ctx, b->session->config.grant, path,
                                       f->rights, b->ticket, &h);
    }
    if (status == VX_WOULD_BLOCK)
        return HELD;
    b->ticket = 0;
    if (status != VX_OK)
        return mint_error(status);
    b->handle = h;
    return exported(b);
}

static int step(struct nodetree_batch *b, const struct node_op *op)
{
    struct nodetree_session *s = b->session;
    struct fid *f;
    int e;
    switch (op->tag) {
    case NODE_OP_WALK:
        return do_walk(b, op->walk);
    case NODE_OP_STAT:
        return do_stat(b, op->stat);
    case NODE_OP_READDIR:
        return do_readdir(b, op->readdir);
    case NODE_OP_READ:
        return do_read(b, op->read);
    case NODE_OP_WRITE:
        return do_write(b, op->write);
    case NODE_OP_CREATE:
        return do_create(b, op->create);
    case NODE_OP_REMOVE:
        return do_remove(b, op->remove);
    case NODE_OP_RENAME:
        return do_rename(b, op->rename);
    case NODE_OP_SETSTAT:
        return do_setstat(b, op->setstat);
    case NODE_OP_SETATTR:
        return do_setattr(b, op->setattr);
    case NODE_OP_DELATTR:
        return do_delattr(b, op->delattr);
    case NODE_OP_SYNC:
        return do_sync(b, op->sync);
    case NODE_OP_WATCH:
        return do_watch(b, op->watch);
    case NODE_OP_EXPORT:
        return do_export(b, op->export);
    case NODE_OP_ATTENUATE:
        if ((e = use(s, op->attenuate->fid, &f)))
            return e;
        if (!fits(b, outcome_size(0)))
            return NODE_ERROR_INVALID;
        f->rights &= op->attenuate->rights;
        if (!(f->rights & NODE_RIGHTS_READ))
            node_unwatch(f);
        return push(b, NODE_OUTCOME_ATTENUATE, nullptr);
    case NODE_OP_CLUNK:
        // The one operation a removed node's fid still takes.
        f = find(s, op->clunk->fid);
        if (!f || !f->id || !fits(b, outcome_size(0)))
            return NODE_ERROR_INVALID;
        release(f);
        return push(b, NODE_OUTCOME_CLUNK, nullptr);
    default:
        return NODE_ERROR_INVALID; // the decoder lets no other tag through
    }
}

// ---- running, holding and ending a batch ----

// Takes the call back from a carriage that was looking after it.
static void reclaim(struct nodetree_batch *b)
{
    if (!b->record)
        return;
    const struct nodetree_session_config *c = &b->session->config;
    b->responder.base = c->holder->unhold(c->holder_ctx, b->record);
    node_free(b->session->tree, b->record);
    b->record = nullptr;
}

static void drop(struct nodetree_batch *b)
{
    reclaim(b);
    wire_responder_drop(&b->responder.base);
}

static void dispose(struct nodetree_batch *b)
{
    struct nodetree *t = b->session->tree;
    if (b->held) {
        struct nodetree_batch **at = &t->held;
        while (*at != b)
            at = &(*at)->next_held;
        *at = b->next_held;
        if (!b->entry)
            b->session->held--;
    }
    if (b->waiting) {
        struct nodetree_batch **at = &b->waiting->head, *before = nullptr;
        while (*at != b) {
            before = *at;
            at = &(*at)->next_waiting;
        }
        *at = b->next_waiting;
        if (b->waiting->tail == b)
            b->waiting->tail = before;
    }
    if (b->node)
        node_unref(b->node);
    if (b->handle.value)
        vx_close(&b->handle);
    while (b->blocks) {
        struct block *k = b->blocks;
        b->blocks = k->next;
        node_free(t, k);
    }
    node_free(t, b->record);
    node_free(t, b->copy);
    node_free(t, b);
}

// Answers with what ran, and the failure if there was one.
static void finish(struct nodetree_batch *b, int error)
{
    if (b->entry) {
        if (b->ring)
            b->ring->done(b->ring, b->tag, error, error ? 0 : b->moved);
        dispose(b);
        return;
    }
    struct node_failure failure = {b->base + b->next, (enum node_error)error};
    struct node_batch_reply reply = {.results = {b->results, b->result}};
    if (error)
        reply.failure = &failure;
    struct wire_handles handles = {};
    reply.handle = wire_put(&handles, b->handle);
    b->handle = (struct handle){};
    reclaim(b);
    enum vx_status status = node_batch_respond(&b->responder, &reply, &handles);
    if (status != VX_OK)
        node_batch_fail(&b->responder, -(int32_t)status);
    wire_responder_drop(&b->responder.base); // if even that could not be sent
    dispose(b);
}

// Keeps a batch that cannot finish yet, with its own copy of what is left to
// run: the request's views go when the handler returns.
static int hold(struct nodetree_batch *b)
{
    struct nodetree_session *s = b->session;
    struct nodetree *t = s->tree;
    if (!b->held && b->entry) {
        // It is its own copy already: nothing of the client's is pointed at.
        b->held = true;
        b->next_held = t->held;
        t->held = b;
    } else if (!b->held) {
        if (s->held == NODETREE_MAX_HELD)
            return NODE_ERROR_NO_SPACE;
        struct node_batch_request rest = {{b->count - b->next, b->ops + b->next}};
        size_t size = WIRE_HEADER + wire_body_size(&node_batch_request_type, &rest);
        b->copy = node_alloc(t, size);
        const struct nodetree_holder *holder = s->config.holder;
        void *record = holder && b->copy ? node_alloc(t, holder->size) : nullptr;
        if (!b->copy || (holder && !record))
            return NODE_ERROR_NO_SPACE;
        struct wire_message m = {.data = b->copy, .capacity = size};
        void *body;
        if (wire_encode(&m, &(struct wire_header){.txid = 1, .kind = WIRE_REQUEST},
                        &node_batch_request_type, &rest, nullptr) ||
            wire_decode_body(&m, &node_batch_request_type, &body)) {
            node_free(t, record);
            return NODE_ERROR_INVALID;
        }
        const struct node_batch_request *copy = body;
        b->ops = copy->ops.data;
        b->count = (uint32_t)copy->ops.count;
        b->base += b->next;
        b->next = 0;
        b->held = true;
        b->next_held = t->held;
        t->held = b;
        s->held++;
        if (holder) {
            b->record = record;
            holder->hold(s->config.holder_ctx, record, &b->responder.base, b);
        }
    }
    if (b->node) {
        struct nodetree_source *source = b->node->source;
        b->waiting = source;
        b->next_waiting = nullptr;
        if (source->tail)
            source->tail->next_waiting = b;
        else
            source->head = b;
        source->tail = b;
        if (b->node->detached) // removed by its own callback: end it
            nodetree_ready(t, source);
    }
    return NODE_OK;
}

static void run(struct nodetree_batch *b)
{
    struct nodetree *t = b->session->tree;
    int error = NODE_OK;
    t->caller = b->session;
    // A held entry's data is taken at each try: the service never reads the
    // client's memory twice.
    if (b->entry && b->own.tag == NODE_OP_WRITE && b->arg.write.data.count)
        memcpy(b->ring->scratch, b->ring->data + b->at, b->arg.write.data.count);
    while (!error && b->next < b->count) {
        error = step(b, &b->ops[b->next]);
        if (error == HELD) {
            error = hold(b);
            if (!error) {
                t->caller = nullptr;
                return;
            }
            if (b->node) {
                node_unref(b->node);
                b->node = nullptr;
            }
        } else if (!error) {
            b->next++;
        }
    }
    t->caller = nullptr;
    finish(b, error);
}

// Runs a batch that waited for a source again, from where it stopped.
static void retry(struct nodetree_batch *b)
{
    struct fid *f = find(b->session, b->fid);
    bool same = f && f->generation == b->generation;
    node_unref(b->node);
    b->node = nullptr;
    if (b->entry && !b->ring)
        dispose(b);
    else if (same)
        run(b);
    else
        finish(b, NODE_ERROR_INVALID); // its fid was clunked
}

void node_resume(struct nodetree_source *source)
{
    // All of them at once: what still cannot go on lines up again, in order.
    struct nodetree_batch *b = source->head;
    source->head = source->tail = nullptr;
    for (struct nodetree_batch *at = b; at; at = at->next_waiting)
        at->waiting = nullptr;
    while (b) {
        struct nodetree_batch *next = b->next_waiting;
        retry(b);
        b = next;
    }
}

void node_busy(struct nodetree *t)
{
    t->busy++;
}

void node_idle(struct nodetree *t)
{
    // Still busy while draining, so that a source made ready by a retried
    // batch waits its turn here.
    while (t->busy == 1 && t->ready_first) {
        struct nodetree_source *source = t->ready_first;
        t->ready_first = source->next;
        if (!t->ready_first)
            t->ready_last = nullptr;
        source->queued = false;
        node_resume(source);
    }
    t->busy--;
}

void nodetree_ready(struct nodetree *t, struct nodetree_source *source)
{
    if (!source->queued && source->head) {
        source->queued = true;
        source->next = nullptr;
        if (t->ready_last)
            t->ready_last->next = source;
        else
            t->ready_first = source;
        t->ready_last = source;
    }
    if (!t->busy) {
        node_busy(t);
        node_idle(t);
    }
}

bool nodetree_call_gone(struct nodetree *t, vx_handle token)
{
    for (struct nodetree_batch *b = t->held; b; b = b->next_held) {
        if (b->record || b->responder.base.to.token.value != token)
            continue;
        node_busy(t);
        drop(b);
        dispose(b);
        node_idle(t);
        return true;
    }
    return false;
}

void nodetree_held_gone(struct nodetree_batch *b)
{
    struct nodetree *t = b->session->tree;
    node_busy(t);
    dispose(b); // the responder is the carriage's, and dropped
    node_idle(t);
}

void nodetree_mint_done(struct nodetree *t, uint64_t ticket, enum vx_status status, struct handle h)
{
    struct nodetree_batch *b = t->held;
    while (b && (!ticket || b->ticket != ticket))
        b = b->next_held;
    if (!b) {
        if (h.value)
            vx_close(&h);
        return;
    }
    node_busy(t);
    b->ticket = 0;
    int error = status == VX_OK ? NODE_OK : mint_error(status);
    if (error) {
        if (h.value)
            vx_close(&h);
    } else {
        b->handle = h;
        error = exported(b);
    }
    if (error) {
        finish(b, error);
    } else {
        b->next++;
        run(b);
    }
    node_idle(t);
}

// ---- sessions ----

struct nodetree_session *nodetree_session_new(struct nodetree *t, struct treenode *root,
                                              const struct nodetree_session_config *config)
{
    if (!root || root->detached)
        return nullptr;
    struct nodetree_session *s = node_alloc(t, sizeof *s);
    if (!s)
        return nullptr;
    s->tree = t;
    s->config = *config;
    if (reserve(s, 0, 0)) {
        node_free(t, s);
        return nullptr;
    }
    uint32_t rights = config->rights;
    for (struct treenode *n = root; n; n = n->parent)
        rights &= n->mask;
    bind(s, 0, root, rights);
    s->next = t->sessions;
    t->sessions = s;
    return s;
}

void nodetree_session_end(struct nodetree_session *s)
{
    struct nodetree *t = s->tree;
    node_busy(t);
    while (s->posted)
        node_detach(s->posted);
    for (struct nodetree_batch *b = t->held, *next; b; b = next) {
        next = b->next_held;
        if (b->session == s) {
            drop(b);
            dispose(b);
        }
    }
    for (uint32_t i = 0; i < s->fids; i++) {
        if (s->fid[i].node)
            release(&s->fid[i]);
    }
    struct nodetree_session **at = &t->sessions;
    while (*at != s)
        at = &(*at)->next;
    *at = s->next;
    node_free(t, s->fid);
    node_free(t, s);
    node_idle(t);
}

void nodetree_session_set_reply_max(struct nodetree_session *s, uint32_t reply_max)
{
    s->config.reply_max = reply_max;
}

uint64_t nodetree_session_grant(const struct nodetree_session *s)
{
    return s->config.grant;
}

struct nodetree_session *nodetree_caller(const struct nodetree *t)
{
    return t->caller;
}

// ---- bulk rings ----

enum node_error nodetree_bulk_attach(struct nodetree_session *s, uint32_t fid,
                                     struct nodetree_bulk *k)
{
    struct fid *f;
    int e = use(s, fid, &f);
    if (e)
        return e;
    if (node_is_dir(f->node))
        return NODE_ERROR_IS_DIRECTORY;
    if (f->node->type == TYPE_SERVICE || f->node->type == TYPE_MOUNT)
        return NODE_ERROR_UNSUPPORTED;
    if (f->bulk)
        return NODE_ERROR_INVALID;
    if (!(f->rights & (NODE_RIGHTS_READ | NODE_RIGHTS_WRITE)))
        return NODE_ERROR_DENIED;
    f->bulk = k;
    return NODE_OK;
}

static struct fid *ringed(struct nodetree_session *s, const struct nodetree_bulk *k)
{
    for (uint32_t i = 0; i < s->fids; i++) {
        if (s->fid[i].node && s->fid[i].bulk == k)
            return &s->fid[i];
    }
    return nullptr;
}

void nodetree_bulk_detach(struct nodetree_session *s, struct nodetree_bulk *k)
{
    struct nodetree *t = s->tree;
    struct fid *f = ringed(s, k);
    if (!f)
        return;
    node_busy(t);
    unring(t, f);
    for (struct nodetree_batch *b = t->held, *next; b; b = next) {
        next = b->next_held;
        if (b->entry && !b->ring && b->session == s)
            dispose(b);
    }
    node_idle(t);
}

void nodetree_bulk_submit(struct nodetree_session *s, struct nodetree_bulk *k,
                          const struct node_sqe *e)
{
    struct nodetree *t = s->tree;
    struct fid *f = ringed(s, k);
    if (!f)
        return;
    bool write = e->head.op == NODE_BULK_WRITE;
    if ((!write && e->head.op != NODE_BULK_READ) || e->head.zero || e->data > k->data_size ||
        e->length > k->data_size - e->data) {
        k->done(k, e->head.tag, NODE_ERROR_INVALID, 0);
        return;
    }
    struct nodetree_batch *b = node_alloc(t, sizeof *b);
    if (!b) {
        k->done(k, e->head.tag, NODE_ERROR_NO_SPACE, 0);
        return;
    }
    uint32_t length = e->length < NODE_BULK_IO ? (uint32_t)e->length : NODE_BULK_IO;
    b->session = s;
    b->stamp = ++t->stamp;
    b->entry = true;
    b->ring = k;
    b->tag = e->head.tag;
    b->at = e->data;
    if (write) {
        b->arg.write = (struct node_op_write){.fid = f->id,
                                              .offset = e->offset,
                                              .data = {length, k->scratch},
                                              .flags = NODE_IO_FLAGS_WAIT};
        b->own = (struct node_op){.tag = NODE_OP_WRITE, .write = &b->arg.write};
    } else {
        b->arg.read = (struct node_op_read){
            .fid = f->id, .offset = e->offset, .max = length, .flags = NODE_IO_FLAGS_WAIT};
        b->own = (struct node_op){.tag = NODE_OP_READ, .read = &b->arg.read};
    }
    b->ops = &b->own;
    b->count = 1;
    node_busy(t);
    run(b);
    node_idle(t);
}

// ---- the protocol ----

static void on_batch(void *ctx, const struct node_batch_request *request,
                     struct node_batch_responder *responder)
{
    struct nodetree_session *s = ctx;
    struct nodetree *t = s->tree;
    struct nodetree_batch *b = node_alloc(t, sizeof *b);
    if (!b) {
        node_batch_fail(responder, -(int32_t)VX_NO_MEMORY);
        return;
    }
    size_t room = responder->base.server->tx_capacity;
    if (room > WIRE_MAX)
        room = WIRE_MAX;
    if (s->config.reply_max && room > s->config.reply_max)
        room = s->config.reply_max;
    // The reply with no results, and room kept for a failure.
    static const struct node_failure failure;
    const struct node_batch_reply empty = {.failure = &failure};
    b->session = s;
    b->stamp = ++t->stamp;
    b->used = WIRE_HEADER + wire_body_size(&node_batch_reply_type, &empty);
    b->room = room > b->used ? room : b->used;
    b->responder = node_batch_keep(responder);
    b->ops = request->ops.data;
    node_busy(t);
    if (request->ops.count > NODE_MAX_OPS) {
        finish(b, NODE_ERROR_TOO_MANY_OPS); // and none of them ran
    } else {
        b->count = (uint32_t)request->ops.count;
        run(b);
    }
    node_idle(t);
}

// Mapping a client's ring is a carriage's to do (lib/nodeserve). The handles
// are closed for us.
static void on_attach_ring(void *ctx, const struct node_attach_ring_request *request,
                           struct wire_handles *handles,
                           struct node_attach_ring_responder *responder)
{
    (void)ctx;
    (void)request;
    (void)handles;
    node_attach_ring_fail(responder, NODE_ERROR_UNSUPPORTED);
}

static enum vx_status share(struct nodetree *t, struct handle memory, bool executable,
                            struct handle *out)
{
    if (t->config.share_memory)
        return t->config.share_memory(t->config.ctx, memory, executable, out);
    uint32_t rights = VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ;
    if (executable)
        rights |= VX_R_MEMORY_MAP_EXEC;
    return vx_duplicate(memory, rights, out);
}

static void on_memory(void *ctx, const struct node_memory_request *request,
                      struct node_memory_responder *responder)
{
    struct nodetree_session *s = ctx;
    struct fid *f;
    int e = use(s, request->fid, &f);
    if (!e) {
        struct treenode *n = f->node;
        if (node_is_dir(n))
            e = NODE_ERROR_IS_DIRECTORY;
        else if (n->type != TYPE_MEMORY)
            e = NODE_ERROR_UNSUPPORTED;
        else if (!(f->rights & NODE_RIGHTS_READ) ||
                 (request->executable &&
                  (!(f->rights & NODE_RIGHTS_EXEC) || !n->memory.executable)))
            e = NODE_ERROR_DENIED;
    }
    struct handle h = {};
    if (!e && share(s->tree, f->node->memory.memory, request->executable, &h) != VX_OK)
        e = NODE_ERROR_IO;
    if (e) {
        node_memory_fail(responder, e);
        return;
    }
    struct wire_handles handles = {};
    struct node_memory_reply reply = {.memory = wire_put(&handles, h),
                                      .size = f->node->memory.size};
    enum vx_status status = node_memory_respond(responder, &reply, &handles);
    if (status != VX_OK)
        node_memory_fail(responder, -(int32_t)status);
}

static void on_post(void *ctx, const struct node_post_request *request,
                    struct wire_handles *handles, struct node_post_responder *responder)
{
    struct nodetree_session *s = ctx;
    struct nodetree *t = s->tree;
    struct handle object = wire_take(handles, request->object);
    struct handle page = wire_take(handles, request->page);
    struct handle signal = wire_take(handles, request->signal);
    char name[NODE_MAX_NAME + 1];
    struct fid *f;
    int e = use(s, request->fid, &f);
    if (!e && !f->node->post)
        e = NODE_ERROR_UNSUPPORTED;
    else if (!e && !(f->rights & NODE_RIGHTS_CREATE))
        e = NODE_ERROR_DENIED;
    else if (!e && !node_name_ok(request->name.data, request->name.count))
        e = NODE_ERROR_BAD_NAME;
    if (!e) {
        memcpy(name, request->name.data, request->name.count);
        name[request->name.count] = '\0';
        struct treenode *made = nullptr;
        node_busy(t);
        t->caller = s;
        e = f->node->post(f->node->post_ctx, s, name, object, page, signal, &made);
        t->caller = nullptr;
        if (made) {
            made->poster = s;
            made->next_posted = s->posted;
            s->posted = made;
        }
        node_idle(t);
    } else {
        struct handle *taken[] = {&object, &page, &signal};
        for (unsigned i = 0; i < 3; i++) {
            if (taken[i]->value)
                vx_close(taken[i]);
        }
    }
    if (e)
        node_post_fail(responder, e);
    else
        node_post_respond(responder);
}

const struct node_server_ops nodetree_ops = {
    .batch = on_batch,
    .attach_ring = on_attach_ring,
    .memory = on_memory,
    .post = on_post,
};
