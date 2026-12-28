// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/space.h>
#include <rt/panic.h>
#include <rt/string.h>

// A node of the space's tree (a treap by start) and of the memory's list.
struct mapping {
    struct list_node of_memory; // first: the list is walked back to records
    struct mapping *left, *right;
    uint32_t priority;
    uint8_t access, ceiling;
    uint64_t start, pages, offset; // offset in pages
    struct memory *memory;         // held
    struct space *space;
};

static struct slab slab = SLAB_INIT(sizeof(struct mapping));
static _Atomic uint32_t priorities = 0x9E3779B9;

void space_reset(void)
{
    slab_reset(&slab);
}

// ---- the tree ----

static uint64_t end_of(const struct mapping *m)
{
    return m->start + m->pages * PAGE_SIZE;
}

// Splits into the records starting below `at` and the rest.
static void split(struct mapping *t, uint64_t at, struct mapping **low, struct mapping **high)
{
    if (!t) {
        *low = *high = nullptr;
    } else if (t->start < at) {
        *low = t;
        split(t->right, at, &t->right, high);
    } else {
        *high = t;
        split(t->left, at, low, &t->left);
    }
}

static struct mapping *join(struct mapping *low, struct mapping *high)
{
    if (!low || !high)
        return low ? low : high;
    if (low->priority > high->priority) {
        low->right = join(low->right, high);
        return low;
    }
    high->left = join(low, high->left);
    return high;
}

static void insert(struct space *s, struct mapping *m)
{
    struct mapping *low, *high;
    m->left = m->right = nullptr;
    split(s->root, m->start, &low, &high);
    s->root = join(join(low, m), high);
    s->count++;
}

static void take_out(struct space *s, struct mapping *m)
{
    struct mapping *low, *middle, *high;
    split(s->root, m->start, &low, &high);
    split(high, m->start + 1, &middle, &high);
    s->root = join(low, high);
    s->count--;
}

// The first record that ends above va.
static struct mapping *from(const struct space *s, uint64_t va)
{
    struct mapping *best = nullptr;
    for (struct mapping *t = s->root; t;) {
        if (end_of(t) > va) {
            best = t;
            t = t->left;
        } else {
            t = t->right;
        }
    }
    return best;
}

static struct mapping *at(const struct space *s, uint64_t va)
{
    struct mapping *m = from(s, va);
    return m && m->start <= va ? m : nullptr;
}

// ---- records ----

static void list_after(struct list_node *after, struct list_node *n)
{
    n->next = after->next;
    n->prev = after;
    after->next->prev = n;
    after->next = n;
}

static void list_remove(struct list_node *n)
{
    n->prev->next = n->next;
    n->next->prev = n->prev;
}

// Under the memory's lock. A new record goes to the head; the tail of a split
// follows its record, so that a walk past the head meets it where it met that.
static void link(struct mapping *r, struct list_node *after)
{
    struct memory *m = r->memory;
    list_after(after, &r->of_memory);
    if (r->access & VX_MAP_WRITE)
        m->writers++;
}

static void unlink(struct mapping *r)
{
    list_remove(&r->of_memory);
    if (r->access & VX_MAP_WRITE)
        r->memory->writers--;
}

static uint32_t record_new(struct space *s, struct mapping **out)
{
    uint32_t status = account_charge(s->pt.payer, sizeof(struct mapping));
    if (status != VX_OK)
        return status;
    *out = slab_alloc(&slab);
    if (!*out) {
        account_uncharge(s->pt.payer, sizeof(struct mapping));
        return VX_NO_MEMORY;
    }
    return VX_OK;
}

static void record_free(struct space *s, struct mapping *r)
{
    slab_free(&slab, r);
    account_uncharge(s->pt.payer, sizeof(struct mapping));
}

// Under the space's lock: r becomes [start, at) and tail [at, end). The tail
// holds the memory too.
static void split_record(struct space *s, struct mapping *r, uint64_t where, struct mapping *tail)
{
    uint64_t first = (where - r->start) / PAGE_SIZE;
    *tail = *r;
    tail->start = where;
    tail->pages = r->pages - first;
    tail->offset = r->offset + first;
    tail->priority = atomic_fetch_add(&priorities, 0x61C88647);
    r->pages = first;
    if (!object_hold(&r->memory->object))
        panic("space: a mapping holds its memory");
    lock_acquire(&r->memory->lock);
    link(tail, &r->of_memory);
    lock_release(&r->memory->lock);
    insert(s, tail);
}

// Splits so that records begin and end at va and end. All or nothing.
static uint32_t split_at_edges(struct space *s, uint64_t va, uint64_t end)
{
    struct mapping *a = at(s, va), *b = at(s, end - 1), *tail[2] = {nullptr, nullptr};
    bool first = a && a->start < va, last = b && end_of(b) > end;
    if (s->count + first + last > VX_MAPPINGS_MAX)
        return VX_LIMIT;
    uint32_t status = VX_OK;
    if (first)
        status = record_new(s, &tail[0]);
    if (status == VX_OK && last)
        status = record_new(s, &tail[1]);
    if (status != VX_OK) {
        if (tail[0])
            record_free(s, tail[0]);
        return status;
    }
    if (first)
        split_record(s, a, va, tail[0]);
    if (last)
        split_record(s, at(s, end - 1), end, tail[1]);
    return VX_OK;
}

// ---- operations ----

uint32_t space_init(struct space *s, struct object *owner, struct account *payer)
{
    *s = (struct space){.lock = LOCK_INIT(RANK_DOMAIN), .owner = owner};
    return pt_init(&s->pt, payer);
}

static bool in_window(uint64_t va, uint64_t pages)
{
    return !(va % PAGE_SIZE) && pages && va >= USER_BASE && va < USER_END &&
           pages <= (USER_END - va) / PAGE_SIZE;
}

static uint64_t lowest_free(const struct space *s, uint64_t pages)
{
    uint64_t va = USER_BASE, bytes = pages * PAGE_SIZE;
    for (;;) {
        struct mapping *m = from(s, va);
        if (!m || (m->start >= va && m->start - va >= bytes))
            return USER_END - va >= bytes ? va : 0;
        va = end_of(m);
    }
}

static enum pt_type type_of(const struct memory *m)
{
    return m->flags & VX_MEM_UNCACHED ? PT_UNCACHED : PT_NORMAL;
}

// The frame may now be written: it has to be published again before it runs. A
// fixed range has no frame records and is never executed.
static void written(const struct memory *m, uint64_t pa)
{
    if (!(m->flags & MEMORY_FIXED))
        atomic_store(&frame_of(pa)->published, 0);
}

// A frame about to be executed is made visible to instruction fetch. Under the
// memory's lock. It is remembered only while nothing can write the frame
// (M01-3 §4.2).
static void publish(struct memory *m, uint64_t pa)
{
    struct frame *f = frame_of(pa);
    bool keep = !m->writers && !atomic_load(&f->pins);
    if (keep && atomic_load(&f->published))
        return;
    machine_code_publish(pa);
    atomic_store(&f->published, keep);
}

static unsigned entry_access(unsigned access)
{
    return (access & VX_MAP_READ ? PT_READ : 0) | (access & VX_MAP_WRITE ? PT_WRITE : 0) |
           (access & VX_MAP_EXEC ? PT_EXEC : 0);
}

// Under both locks: writes the leaf for page n of the record's memory.
static uint32_t enter(struct space *s, struct mapping *r, uint64_t va, uint64_t pa)
{
    if (r->access & VX_MAP_EXEC)
        publish(r->memory, pa);
    else if (r->access & VX_MAP_WRITE)
        written(r->memory, pa);
    return pt_map(&s->pt, va, pa, entry_access(r->access), type_of(r->memory));
}

uint32_t space_map(struct space *s, struct memory *m, uint64_t offset, uint64_t pages,
                   uint64_t hint, unsigned access, unsigned ceiling, uint64_t *out)
{
    if (!(access & VX_MAP_READ) || access & ~7u ||
        (access & VX_MAP_WRITE && access & VX_MAP_EXEC) || !pages || offset > m->max_pages ||
        pages > m->max_pages - offset || (hint && !in_window(hint, pages)) ||
        pages > (USER_END - USER_BASE) / PAGE_SIZE)
        return VX_INVALID;
    bool exec = access & VX_MAP_EXEC;
    if (exec && !(m->flags & VX_MEM_EXEC))
        return VX_NO_RIGHTS;

    LOCKED(&s->lock);
    if (s->closed)
        return VX_REVOKED;
    if (s->count >= VX_MAPPINGS_MAX)
        return VX_LIMIT;
    uint64_t va = hint ? hint : lowest_free(s, pages);
    if (!va)
        return VX_LIMIT;
    struct mapping *next = from(s, va);
    if (next && next->start < va + pages * PAGE_SIZE)
        return VX_INVALID;
    struct mapping *r;
    uint32_t status = record_new(s, &r);
    if (status != VX_OK)
        return status;
    if (!object_hold(&m->object)) {
        record_free(s, r);
        return VX_REVOKED;
    }
    *r = (struct mapping){.priority = atomic_fetch_add(&priorities, 0x61C88647),
                          .access = (uint8_t)access,
                          .ceiling = (uint8_t)ceiling,
                          .start = va,
                          .pages = pages,
                          .offset = offset,
                          .memory = m,
                          .space = s};
    insert(s, r);
    lock_acquire(&m->lock);
    link(r, &m->mappings);
    // Present pages of an eager memory need no fault: up to one step of them.
    for (uint64_t i = 0; m->flags & VX_MEM_EAGER && i < pages && i < SPACE_STEP; i++) {
        uint64_t pa;
        if (offset + i < m->pages && memory_page(m, offset + i, false, &pa) == VX_OK && pa &&
            enter(s, r, va + i * PAGE_SIZE, pa) != VX_OK)
            break; // a later fault fills it, or reports why not
    }
    lock_release(&m->lock);
    if (exec)
        machine_sync_cores(s);
    *out = va;
    return VX_OK;
}

// Removes the entries of up to SPACE_STEP present pages of [va, end). Returns
// where it stopped.
static uint64_t strip(struct space *s, uint64_t va, uint64_t end)
{
    uint64_t first = va;
    unsigned done = 0;
    for (; va < end && done < SPACE_STEP; va += PAGE_SIZE) {
        uint64_t pa;
        unsigned access;
        if (pt_walk(&s->pt, va, &pa, &access))
            done++;
        pt_unmap(&s->pt, va);
        if (va - first >= 2048 * PAGE_SIZE - PAGE_SIZE) { // a step is bounded
            va += PAGE_SIZE;
            break;
        }
    }
    if (done)
        machine_tlb_flush(s, first, (va - first) / PAGE_SIZE);
    return va;
}

// Under the space's lock: removes a whole record whose entries are gone.
static void remove(struct space *s, struct mapping *r)
{
    struct memory *m = r->memory;
    lock_acquire(&m->lock);
    unlink(r);
    lock_release(&m->lock);
    take_out(s, r);
    record_free(s, r);
    object_drop(&m->object);
}

uint32_t space_unmap(struct space *s, uint64_t *va, uint64_t *pages)
{
    if (!in_window(*va, *pages))
        return VX_INVALID;
    uint64_t end = *va + *pages * PAGE_SIZE;
    LOCKED(&s->lock);
    if (s->closed)
        return VX_REVOKED;
    struct mapping *r = from(s, *va);
    if (!r || r->start >= end) {
        *va = end;
        *pages = 0;
        return VX_OK;
    }
    uint32_t status = split_at_edges(s, *va, end);
    if (status != VX_OK)
        return status;
    r = from(s, *va);
    // Entries first, the flush, and only then the record and its hold.
    uint64_t stop = strip(s, r->start, end_of(r));
    if (stop == end_of(r)) {
        remove(s, r);
    } else {
        // The part done leaves the record.
        uint64_t n = (stop - r->start) / PAGE_SIZE;
        take_out(s, r);
        r->start = stop;
        r->pages -= n;
        r->offset += n;
        insert(s, r);
    }
    r = from(s, stop);
    uint64_t next = r && r->start < end ? stop : end;
    *pages = (end - next) / PAGE_SIZE;
    *va = next;
    return VX_OK;
}

uint32_t space_protect(struct space *s, uint64_t *va, uint64_t *pages, unsigned access)
{
    if (!in_window(*va, *pages) || !(access & VX_MAP_READ) || access & ~7u ||
        (access & VX_MAP_WRITE && access & VX_MAP_EXEC))
        return VX_INVALID;
    uint64_t end = *va + *pages * PAGE_SIZE;
    LOCKED(&s->lock);
    if (s->closed)
        return VX_REVOKED;
    // Nothing changes if any mapping in the range does not allow it.
    for (struct mapping *r = from(s, *va); r && r->start < end; r = from(s, end_of(r))) {
        if (access & ~r->ceiling || (access & VX_MAP_EXEC && !(r->memory->flags & VX_MEM_EXEC)))
            return VX_NO_RIGHTS;
    }
    struct mapping *r = from(s, *va);
    if (!r || r->start >= end) {
        *va = end;
        *pages = 0;
        return VX_OK;
    }
    uint32_t status = split_at_edges(s, *va, end);
    if (status != VX_OK)
        return status;
    r = from(s, *va);
    uint64_t start = r->start, stop = end_of(r);
    if (r->pages > SPACE_STEP) {
        struct mapping *tail;
        status = s->count >= VX_MAPPINGS_MAX ? VX_LIMIT : record_new(s, &tail);
        if (status != VX_OK)
            return status;
        stop = start + SPACE_STEP * PAGE_SIZE;
        split_record(s, r, stop, tail);
    }

    struct memory *m = r->memory;
    bool exec = access & VX_MAP_EXEC;
    // Entries lose write before anything is published or becomes executable.
    for (uint64_t v = start; v < stop; v += PAGE_SIZE)
        pt_protect(&s->pt, v, PT_READ);
    machine_tlb_flush(s, start, r->pages);
    lock_acquire(&m->lock);
    if (r->access & VX_MAP_WRITE)
        m->writers--;
    r->access = (uint8_t)access;
    if (access & VX_MAP_WRITE)
        m->writers++;
    for (uint64_t v = start; v < stop; v += PAGE_SIZE) {
        uint64_t pa;
        unsigned had;
        if (!pt_walk(&s->pt, v, &pa, &had))
            continue;
        if (enter(s, r, v, pa) != VX_OK)
            panic("space: a present leaf needs no table");
    }
    lock_release(&m->lock);
    machine_tlb_flush(s, start, r->pages);

    r = from(s, stop);
    uint64_t next = r && r->start < end ? (r->start > stop ? r->start : stop) : end;
    *pages = (end - next) / PAGE_SIZE;
    *va = next;
    if (exec && !*pages)
        machine_sync_cores(s);
    return VX_OK;
}

// Under the space's lock: makes the leaf for va, or says why it
// cannot.
static enum fault_result resolve(struct space *s, struct mapping *r, uint64_t va)
{
    struct memory *m = r->memory;
    uint64_t page = va & ~(uint64_t)(PAGE_SIZE - 1);
    uint64_t n = r->offset + (page - r->start) / PAGE_SIZE;
    LOCKED(&m->lock);
    if (n >= m->pages)
        return FAULT_BUS;
    uint64_t pa;
    uint32_t status = memory_page(m, n, true, &pa);
    if (status == VX_OK)
        status = enter(s, r, page, pa);
    return status == VX_OK ? FAULT_DONE : FAULT_NO_MEMORY;
}

enum fault_result space_fault(struct space *s, uint64_t va, unsigned access)
{
    LOCKED(&s->lock);
    struct mapping *r = va >= USER_BASE && va < USER_END ? at(s, va) : nullptr;
    if (!r)
        return FAULT_UNMAPPED;
    if (access & ~r->access)
        return FAULT_PERMISSION;
    uint64_t pa;
    unsigned have;
    if (pt_walk(&s->pt, va, &pa, &have) && !(entry_access(access) & ~have)) {
        // Another core got there, or the entry this one holds is stale.
        machine_tlb_flush(s, va & ~(uint64_t)(PAGE_SIZE - 1), 1);
        return FAULT_DONE;
    }
    return resolve(s, r, va);
}

static uint32_t copy(struct space *s, void *kernel, uint64_t va, size_t n, unsigned access)
{
    if (va < USER_BASE || va > USER_END || n > USER_END - va)
        return VX_INVALID;
    uint8_t *at_kernel = kernel;
    while (n) {
        size_t chunk = PAGE_SIZE - va % PAGE_SIZE;
        if (chunk > n)
            chunk = n;
        LOCKED(&s->lock);
        struct mapping *r = at(s, va);
        // Uncached, contiguous and window mappings are no call buffers.
        if (!r || access & ~r->access || r->memory->flags & (VX_MEM_UNCACHED | VX_MEM_CONTIGUOUS))
            return VX_INVALID;
        struct memory *m = r->memory;
        uint64_t page = r->offset + (va - r->start) / PAGE_SIZE;
        LOCKED(&m->lock);
        if (page >= m->pages)
            return VX_INVALID;
        uint64_t pa;
        uint32_t status = memory_page(m, page, true, &pa);
        if (status != VX_OK)
            return status;
        uint8_t *at_user = (uint8_t *)machine_phys(pa) + va % PAGE_SIZE;
        if (access == VX_MAP_WRITE) {
            memcpy(at_user, at_kernel, chunk);
            written(m, pa);
        } else {
            memcpy(at_kernel, at_user, chunk);
        }
        at_kernel += chunk;
        va += chunk;
        n -= chunk;
    }
    return VX_OK;
}

uint32_t space_copy_in(struct space *s, void *to, uint64_t va, size_t n)
{
    return copy(s, to, va, n, VX_MAP_READ);
}

uint32_t space_copy_out(struct space *s, uint64_t va, const void *from_kernel, size_t n)
{
    return copy(s, (void *)from_kernel, va, n, VX_MAP_WRITE);
}

// The mapping at the cursor: strips one step of its entries past the new size,
// or passes it.
static void resize_walk(struct memory *m, struct resize *rs)
{
    lock_acquire(&m->lock);
    struct list_node *node = rs->cursor.next;
    if (node == &m->mappings) {
        list_remove(&rs->cursor);
        rs->walking = false;
        lock_release(&m->lock);
        return;
    }
    struct mapping *r = (struct mapping *)node;
    struct space *s = r->space;
    // A record keeps its domain from being reaped, so the owner can be pinned.
    struct object *owner = object_pin(object_weak(s->owner));
    lock_release(&m->lock);
    if (!owner)
        return; // ending: the record is going
    lock_acquire(&s->lock);
    lock_acquire(&m->lock);
    // Still the record after the cursor, and still this space's?
    if (rs->cursor.next == node && r->space == s) {
        uint64_t keep = rs->pages > r->offset ? rs->pages - r->offset : 0;
        uint64_t from_va = r->start + (keep < r->pages ? keep : r->pages) * PAGE_SIZE;
        if (rs->va > from_va)
            from_va = rs->va;
        uint64_t stop = from_va < end_of(r) ? strip(s, from_va, end_of(r)) : end_of(r);
        if (stop < end_of(r)) {
            rs->va = stop;
        } else {
            rs->va = 0;
            list_remove(&rs->cursor);
            list_after(node, &rs->cursor);
        }
    }
    lock_release(&m->lock);
    lock_release(&s->lock);
    object_unpin(owner);
}

uint32_t space_resize(struct memory *m, uint64_t pages, struct resize *rs, bool *done,
                      uint64_t *old_pages)
{
    *done = false;
    if (!(m->flags & VX_MEM_RESIZABLE) || pages > m->max_pages)
        return VX_INVALID;
    if (rs->walking) {
        resize_walk(m, rs);
        return VX_OK;
    }
    LOCKED(&m->lock);
    if (!rs->started) {
        // A shrink that was abandoned finishes first: a grow never shows old
        // contents.
        if (m->resizing)
            return m->abandoned ? VX_OK : VX_BUSY;
        m->resizing = rs->started = true;
        rs->pages = pages;
        *old_pages = m->pages;
        // The size first: no new entry or copy reaches the tail.
        if (pages < m->pages) {
            m->trim_from = pages;
            rs->walking = true;
            list_after(&m->mappings, &rs->cursor);
        } else {
            m->trim_from = pages;
        }
        m->pages = pages;
        return VX_OK;
    }
    if (m->trim_from == m->pages && m->tree && !memory_trim(m, m->pages, SPACE_STEP))
        return VX_OK;
    m->resizing = false;
    *done = true;
    return VX_OK;
}

void space_resize_abort(struct memory *m, struct resize *rs)
{
    if (!rs->started)
        return;
    {
        LOCKED(&m->lock);
        m->rest = *rs;
        m->abandoned = true;
        if (rs->walking) { // the cursor moves with the record
            m->rest.cursor.prev->next = &m->rest.cursor;
            m->rest.cursor.next->prev = &m->rest.cursor;
        }
        *rs = (struct resize){0};
    }
    if (!object_hold(&m->object))
        panic("space: a resize holds its memory");
    object_queue(&m->object, QUEUE_RECLAIM);
}

enum job_result space_resize_rest(struct memory *m)
{
    bool done = false;
    uint64_t old;
    space_resize(m, m->rest.pages, &m->rest, &done, &old);
    if (!done)
        return JOB_AGAIN;
    {
        LOCKED(&m->lock);
        m->abandoned = false;
        m->rest = (struct resize){0};
    }
    object_drop(&m->object);
    return JOB_PARKED;
}

bool space_close(struct space *s)
{
    LOCKED(&s->lock);
    s->closed = true;
    struct mapping *r = s->root;
    if (!r)
        return true;
    uint64_t stop = strip(s, r->start, end_of(r));
    if (stop == end_of(r)) {
        remove(s, r);
    } else {
        uint64_t n = (stop - r->start) / PAGE_SIZE;
        take_out(s, r);
        r->start = stop;
        r->pages -= n;
        r->offset += n;
        insert(s, r);
    }
    return !s->root;
}

void space_destroy(struct space *s)
{
    machine_space_retire(s);
    pt_destroy(&s->pt);
}
