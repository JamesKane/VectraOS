// SPDX-License-Identifier: BSD-2-Clause
// The portable core against the host machine (M01-2 §7, M01-3 §7).
#include <kbase/asid.h>
#include <kbase/domain.h>
#include <rt/test.h>

#include <signal.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)

static void boot(void)
{
    host_boot();
    account_reset();
    object_reset();
    space_reset();
    memory_register();
    domain_register();
}

static void drain(void)
{
    for (int i = 0; i < 100000 && object_work(8, 1); i++)
        CHECK(host_tlb_sound());
    CHECK(!object_work(0, 0));
}

static void test_frames(void)
{
    boot();
    uint64_t all = frame_free_count();
    static uint64_t got[16384];
    size_t n = 0;
    while (n < 16384 && (got[n] = frame_alloc(0)))
        n++;
    CHECK(n == all && frame_free_count() == 0);
    CHECK(*(uint64_t *)machine_phys(got[0]) == 0); // zeroed, not the poison
    for (size_t i = 0; i < n; i++)
        frame_free(got[i], 0);
    CHECK(frame_free_count() == all);
    // Merged back: a large run is there again.
    uint64_t run = frame_alloc(FRAME_ORDER_MAX);
    CHECK(run && run % (PAGE_SIZE << FRAME_ORDER_MAX) == 0);
    frame_free(run, FRAME_ORDER_MAX);

    // A pinned frame outlives its release.
    uint64_t pa = frame_alloc(0);
    frame_pin(pa);
    frame_pin(pa);
    frame_release(pa);
    CHECK(frame_free_count() == all - 1);
    frame_unpin(pa);
    CHECK(frame_free_count() == all - 1);
    frame_unpin(pa);
    CHECK(frame_free_count() == all);
}

// A run longer than the largest block, and given back page by page.
static void test_runs(void)
{
    boot();
    uint64_t all = frame_free_count();
    const uint64_t each = UINT64_C(1) << FRAME_ORDER_MAX;
    CHECK(!frame_alloc_run(0) && !frame_alloc_run(all + 1));
    const uint64_t sizes[] = {1, 3, each, each + 1, 3 * each - 5};
    for (unsigned i = 0; i < sizeof sizes / sizeof *sizes; i++) {
        uint64_t pa = frame_alloc_run(sizes[i]);
        CHECK(pa && frame_free_count() == all - sizes[i]);
        if (!pa)
            continue;
        CHECK(*(uint64_t *)machine_phys(pa + (sizes[i] - 1) * PAGE_SIZE) == 0);
        for (uint64_t n = 0; n < sizes[i]; n++)
            frame_free(pa + n * PAGE_SIZE, 0);
        CHECK(frame_free_count() == all);
    }
    // Merged back: the longest is there again.
    uint64_t pa = frame_alloc_run(3 * each);
    CHECK(pa);
    for (uint64_t n = 0; pa && n < 3 * each; n++)
        frame_free(pa + n * PAGE_SIZE, 0);
}

static void test_accounts(void)
{
    boot();
    struct account *root = account_root(1000), *child, *grand, *no;
    CHECK(account_child(root, 1001, &no) == VX_BUDGET);
    CHECK(account_child(root, 600, &child) == VX_OK);
    CHECK(account_used(root) == 600);
    CHECK(account_child(child, 200, &grand) == VX_OK);
    CHECK(account_charge(grand, 150) == VX_OK);
    CHECK(account_charge(grand, 51) == VX_BUDGET);
    // The child ends: what it did not use goes back; the grandchild's stays.
    account_end(child);
    account_release(child);
    CHECK(account_used(root) == 200);
    account_end(grand);
    account_release(grand);
    CHECK(account_used(root) == 150 && account_count() == 3);
    account_uncharge(grand, 150);
    CHECK(account_used(root) == 0 && account_count() == 1);

    struct account *a = root;
    uint32_t status = VX_OK;
    unsigned depth = 1;
    while (status == VX_OK && depth < 100) {
        status = account_child(a, 0, &a);
        depth += status == VX_OK;
    }
    CHECK(status == VX_LIMIT && depth == VX_DOMAIN_DEPTH_MAX);
}

static struct domain *first(void)
{
    struct domain *d;
    CHECK(domain_first(32 * MIB, &d) == VX_OK);
    return d;
}

static void test_handles(void)
{
    boot();
    struct domain *d = first();
    struct memory *m;
    CHECK(memory_new(d->account, 4, 0, 0, &m) == VX_OK);
    uint64_t h, h2;
    CHECK(handle_install(&d->handles, &m->object, VX_R_MEMORY_MAP_READ, &h) == VX_OK);
    CHECK(h != 0);
    {
        PINNED p = {0};
        CHECK(handle_get(&d->handles, h, 1u << VX_KIND_MEMORY, &p) == VX_OK);
        CHECK(p.object == &m->object && p.rights == VX_R_MEMORY_MAP_READ);
        PINNED q = {0};
        CHECK(handle_get(&d->handles, h, 1u << VX_KIND_DOMAIN, &q) == VX_BAD_HANDLE);
        CHECK(handle_get(&d->handles, h + (UINT64_C(1) << HANDLE_SLOT_BITS), 1u << VX_KIND_MEMORY,
                         &q) == VX_BAD_HANDLE);
        CHECK(handle_get(&d->handles, 100000, 1u << VX_KIND_MEMORY, &q) == VX_BAD_HANDLE);
        // Ended early: the handle answers revoked, and its close still works.
        object_end(&m->object);
        CHECK(handle_get(&d->handles, h, 1u << VX_KIND_MEMORY, &q) == VX_REVOKED);
    }
    CHECK(handle_close(&d->handles, h) == VX_OK);
    CHECK(handle_close(&d->handles, h) == VX_BAD_HANDLE);
    drain();

    // A closed value stays dead when its slot is used again.
    CHECK(memory_new(d->account, 1, 0, 0, &m) == VX_OK);
    CHECK(handle_install(&d->handles, &m->object, 0, &h2) == VX_OK);
    CHECK(h2 != h);
    CHECK(handle_close(&d->handles, h2) == VX_OK);
    drain();

    // All the table holds, and no more; reserving is all or none.
    static uint32_t slots[VX_HANDLES_MAX + 1];
    CHECK(handle_reserve(&d->handles, VX_HANDLES_MAX - 1, slots) == VX_OK);
    uint32_t two[2];
    CHECK(handle_reserve(&d->handles, 2, two) == VX_LIMIT);
    handle_unreserve(&d->handles, VX_HANDLES_MAX - 1, slots);
    CHECK(handle_reserve(&d->handles, 2, two) == VX_OK);
    handle_unreserve(&d->handles, 2, two);

    // An object given up before it was published, and pinned by someone who
    // guessed its name: the slot is free once the pin goes, and not before.
    struct object *o, *next;
    CHECK(object_new(VX_KIND_MEMORY, d->account, &o) == VX_OK);
    struct weak w = object_weak(o);
    CHECK(object_pin(w) == o);
    object_end_unpublished(o);
    CHECK(!object_pin(w));
    CHECK(object_new(VX_KIND_MEMORY, d->account, &next) == VX_OK && next != o);
    object_end_unpublished(next);
    object_unpin(o);
    CHECK(object_new(VX_KIND_MEMORY, d->account, &next) == VX_OK && next == o);
    object_end_unpublished(next);
}

static void test_space(void)
{
    boot();
    struct domain *d = first();
    struct space *s = &d->space;
    struct memory *m, *code;
    CHECK(memory_new(d->account, 8, 0, 0, &m) == VX_OK);
    CHECK(memory_new(d->account, 200, VX_MEM_EXEC, 0, &code) == VX_OK);

    uint64_t va, other;
    const unsigned rw = VX_MAP_READ | VX_MAP_WRITE, rx = VX_MAP_READ | VX_MAP_EXEC;
    CHECK(space_map(s, m, 0, 8, 0, rw, rw, &va) == VX_OK && va == USER_BASE);
    CHECK(space_map(s, m, 0, 8, va + PAGE_SIZE, rw, rw, &other) == VX_INVALID); // overlap
    CHECK(space_map(s, m, 0, 9, 0, rw, rw, &other) == VX_INVALID);              // past the end
    CHECK(space_map(s, m, 0, 1, 0, rw | VX_MAP_EXEC, 7, &other) == VX_INVALID); // W and X
    CHECK(space_map(s, m, 0, 1, 0, rx, 7, &other) == VX_NO_RIGHTS);             // no EXEC flag
    CHECK(space_map(s, m, 0, 1, 0x1000, rw, rw, &other) == VX_INVALID);         // below the window
    CHECK(space_map(s, m, 0, 1, UINT64_C(0x7FFFFFC000), VX_MAP_READ, 1, &other) == VX_INVALID);

    // Demand fill.
    CHECK(host_translate(s->pt.root, va, PT_READ) == 0);
    CHECK(space_fault(s, va, VX_MAP_WRITE) == FAULT_DONE);
    uint64_t pa = host_translate(s->pt.root, va, PT_WRITE);
    CHECK(pa != 0);
    CHECK(space_fault(s, va + 8 * PAGE_SIZE, VX_MAP_READ) == FAULT_UNMAPPED);
    CHECK(space_fault(s, va, VX_MAP_EXEC) == FAULT_PERMISSION);

    // Copies, across a page boundary, filling what is absent.
    const char text[] = "across the boundary";
    char back[sizeof text];
    CHECK(space_copy_out(s, va + PAGE_SIZE - 5, text, sizeof text) == VX_OK);
    CHECK(space_copy_in(s, back, va + PAGE_SIZE - 5, sizeof back) == VX_OK);
    CHECK(memcmp(text, back, sizeof text) == 0);
    CHECK(space_copy_in(s, back, va + 8 * PAGE_SIZE - 3, sizeof back) == VX_INVALID);
    CHECK(space_copy_in(s, back, UINT64_MAX - 3, sizeof back) == VX_INVALID);
    CHECK(space_copy_in(s, back, 0, 1) == VX_INVALID);

    // Protect splits; the ceiling holds.
    uint64_t at = va + 2 * PAGE_SIZE, pages = 2;
    CHECK(space_protect(s, &at, &pages, VX_MAP_READ) == VX_OK && pages == 0);
    CHECK(space_fault(s, va + 2 * PAGE_SIZE, VX_MAP_WRITE) == FAULT_PERMISSION);
    CHECK(space_fault(s, va + 4 * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    CHECK(s->count == 3);
    at = va, pages = 1;
    CHECK(space_protect(s, &at, &pages, rx) == VX_NO_RIGHTS);

    // Unmap: the entry goes from the TLB before the call returns.
    CHECK(space_fault(s, va + PAGE_SIZE, VX_MAP_READ) == FAULT_DONE);
    CHECK(host_translate(s->pt.root, va + PAGE_SIZE, PT_READ));
    at = va + PAGE_SIZE, pages = 1;
    CHECK(space_unmap(s, &at, &pages) == VX_OK && pages == 0);
    CHECK(host_translate(s->pt.root, va + PAGE_SIZE, PT_READ) == 0);
    CHECK(host_tlb_sound());
    at = va, pages = 8;
    for (int i = 0; pages && i < 100; i++)
        CHECK(space_unmap(s, &at, &pages) == VX_OK);
    CHECK(pages == 0 && s->count == 0 && m->writers == 0);

    // Code: written, then made executable; never both.
    uint64_t cva;
    CHECK(space_map(s, code, 0, 200, 0, rw, 7, &cva) == VX_OK);
    for (int i = 0; i < 200; i++)
        CHECK(space_fault(s, cva + (uint64_t)i * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    host_published = host_synced = 0;
    at = cva, pages = 200;
    int steps = 0;
    while (pages && steps++ < 100)
        CHECK(space_protect(s, &at, &pages, rx) == VX_OK);
    CHECK(pages == 0 && steps == 4 && host_published == 200 && host_synced == 1);
    CHECK(host_translate(s->pt.root, cva, PT_EXEC) && !host_translate(s->pt.root, cva, PT_WRITE));
    // A writable alias: the frame is not remembered as published.
    uint64_t alias, exec2;
    CHECK(space_map(s, code, 0, 1, 0, rw, rw, &alias) == VX_OK);
    host_published = 0;
    CHECK(space_map(s, code, 0, 1, 0, rx, rx, &exec2) == VX_OK);
    CHECK(space_fault(s, exec2, VX_MAP_EXEC) == FAULT_DONE);
    CHECK(host_published == 1);

    object_drop(&m->object);
    object_drop(&code->object);
    drain();
}

static void test_resize(void)
{
    boot();
    struct domain *d = first();
    struct space *s = &d->space;
    struct memory *m;
    CHECK(memory_new(d->account, 0, VX_MEM_RESIZABLE, 1000, &m) == VX_OK);
    uint64_t a, b;
    const unsigned rw = VX_MAP_READ | VX_MAP_WRITE;
    CHECK(space_map(s, m, 0, 1000, 0, rw, rw, &a) == VX_OK);
    CHECK(space_fault(s, a, VX_MAP_READ) == FAULT_BUS);

    struct resize r = {0};
    bool done = false;
    uint64_t old = 99;
    for (int i = 0; !done && i < 100; i++)
        CHECK(space_resize(m, 300, &r, &done, &old) == VX_OK);
    CHECK(done && old == 0);
    CHECK(space_map(s, m, 100, 200, 0, rw, rw, &b) == VX_OK);
    for (int i = 0; i < 300; i++)
        CHECK(space_fault(s, a + (uint64_t)i * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    CHECK(space_fault(s, b + 150 * PAGE_SIZE, VX_MAP_READ) == FAULT_DONE);
    CHECK(host_translate(s->pt.root, a + 299 * PAGE_SIZE, PT_WRITE));
    CHECK(host_translate(s->pt.root, b + 150 * PAGE_SIZE, PT_READ));

    uint64_t free_before = frame_free_count();
    r = (struct resize){0};
    done = false;
    int steps = 0;
    for (; !done && steps < 100; steps++) {
        CHECK(space_resize(m, 10, &r, &done, &old) == VX_OK);
        // A split in the middle of the walk is still walked.
        if (steps == 2) {
            uint64_t at = a + 100 * PAGE_SIZE, pages = 1;
            CHECK(space_unmap(s, &at, &pages) == VX_OK);
        }
        CHECK(host_tlb_sound());
    }
    CHECK(done && old == 300 && steps > 8);
    CHECK(frame_free_count() >= free_before + 290);
    CHECK(!host_translate(s->pt.root, a + 299 * PAGE_SIZE, PT_READ));
    CHECK(!host_translate(s->pt.root, b + 150 * PAGE_SIZE, PT_READ));
    CHECK(space_fault(s, a + 10 * PAGE_SIZE, VX_MAP_READ) == FAULT_BUS);
    object_drop(&m->object);
}

// A walk part way through a mapping that is then unmapped starts the next one
// from its beginning.
static void test_walk_unmapped(bool reused)
{
    boot();
    struct domain *d = first();
    struct space *s = &d->space;
    struct memory *m;
    CHECK(memory_new(d->account, 0, VX_MEM_RESIZABLE, 1000, &m) == VX_OK);
    struct resize r = {0};
    bool done = false;
    uint64_t old, low, high;
    for (int i = 0; !done && i < 100; i++)
        CHECK(space_resize(m, 300, &r, &done, &old) == VX_OK);
    const unsigned rw = VX_MAP_READ | VX_MAP_WRITE;
    CHECK(space_map(s, m, 0, 300, 0, rw, rw, &low) == VX_OK);
    CHECK(space_map(s, m, 0, 300, 0, rw, rw, &high) == VX_OK && high > low);
    for (int i = 0; i < 300; i++) {
        CHECK(space_fault(s, low + (uint64_t)i * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
        CHECK(space_fault(s, high + (uint64_t)i * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    }
    r = (struct resize){0};
    done = false;
    // The newest mapping is walked first: stop part way in it and unmap it.
    CHECK(space_resize(m, 0, &r, &done, &old) == VX_OK);
    CHECK(space_resize(m, 0, &r, &done, &old) == VX_OK && r.walk.va > high);
    uint64_t at = high, pages = 300;
    while (pages)
        CHECK(space_unmap(s, &at, &pages) == VX_OK);
    // The freed record is the next one made: the tail of the other mapping,
    // where the walk goes next.
    if (reused) {
        at = low, pages = 1;
        CHECK(space_unmap(s, &at, &pages) == VX_OK);
    }
    for (int i = 0; !done && i < 100; i++)
        CHECK(space_resize(m, 0, &r, &done, &old) == VX_OK);
    CHECK(done);
    for (int i = 0; i < 300; i++)
        CHECK(!host_translate(s->pt.root, low + (uint64_t)i * PAGE_SIZE, PT_READ));
    CHECK(host_tlb_sound());
    object_drop(&m->object);
}

static _Atomic uint64_t tags[3];
static unsigned during_rollover;

static void while_rolling_over(void)
{
    uint16_t id;
    // Its entries are still in the cores' TLBs, under an id no longer its own.
    CHECK(asid_flush_for(atomic_load(&tags[0]), &id) == ASID_FLUSH_ALL);
    during_rollover++;
}

static void test_asid_rollover(void)
{
    boot();
    asid_init(3);
    uint16_t id;
    CHECK(asid_flush_for(0, &id) == ASID_FLUSH_NONE);
    CHECK(asid_get(&tags[0]) == 1 && asid_get(&tags[1]) == 2);
    CHECK(asid_flush_for(atomic_load(&tags[0]), &id) == ASID_FLUSH_ID && id == 1);
    host_on_flush_all = while_rolling_over;
    CHECK(asid_get(&tags[2]) == 1 && during_rollover == 1);
    host_on_flush_all = nullptr;
    asid_init(256);
}

// Creates a child with memory mapped and handles held, kills it, and reaps.
static void one_life(struct domain *parent)
{
    struct domain *c;
    CHECK(domain_new(parent, 0, 10, 4 * MIB, &c) == VX_OK);
    uint64_t handle;
    CHECK(object_hold(&c->object));
    CHECK(handle_install(&parent->handles, &c->object, VX_R_MANAGE, &handle) == VX_OK);
    struct memory *m;
    CHECK(memory_new(c->account, 300, VX_MEM_EAGER, 0, &m) == VX_OK);
    uint64_t next = 0;
    bool done = false;
    while (!done)
        CHECK(memory_fill(m, &next, 64, &done) == VX_OK);
    uint64_t va, h;
    CHECK(space_map(&c->space, m, 0, 300, 0, 3, 3, &va) == VX_OK);
    CHECK(host_translate(c->space.pt.root, va, PT_WRITE));
    CHECK(handle_install(&c->handles, &m->object, 0, &h) == VX_OK);
    // A grandchild dies with its parent's last MANAGE handle.
    struct domain *g;
    CHECK(domain_new(c, 0, 10, 1 * MIB, &g) == VX_OK);
    uint64_t gh;
    CHECK(handle_install(&c->handles, &g->object, VX_R_MANAGE, &gh) == VX_OK);

    domain_kill(c, VX_CAUSE_KILLED, 7);
    domain_kill(c, VX_CAUSE_EXIT, 8); // only the first counts
    CHECK(!domain_is_dead(c));
    drain();
    CHECK(domain_is_dead(c) && c->cause == VX_CAUSE_KILLED && c->end_code == 7);
    uint32_t slot;
    CHECK(handle_reserve(&c->handles, 1, &slot) == VX_REVOKED);
    CHECK(space_map(&c->space, m, 0, 1, 0, 3, 3, &va) == VX_REVOKED);
    // Still held: its account refuses, and is nobody else's meanwhile.
    struct domain *other;
    CHECK(domain_new(parent, 0, 10, 1 * MIB, &other) == VX_OK);
    CHECK(other->account != c->account && account_charge(c->account, 1) == VX_BUDGET);
    CHECK(object_hold(&other->object));
    uint64_t nh;
    CHECK(handle_install(&parent->handles, &other->object, VX_R_MANAGE, &nh) == VX_OK);
    domain_kill(other, VX_CAUSE_KILLED, 0);
    drain();
    CHECK(handle_close(&parent->handles, nh) == VX_OK);
    object_drop(&other->object);
    CHECK(handle_close(&parent->handles, handle) == VX_OK);
    object_drop(&c->object); // the creator's own
    drain();
}

static void test_domains(void)
{
    boot();
    struct domain *d = first();
    one_life(d); // grows the pools
    uint64_t used = account_used(d->account), frames = frame_free_count();
    unsigned accounts = account_count();
    for (int i = 0; i < 20; i++)
        one_life(d);
    CHECK(account_used(d->account) == used);
    CHECK(account_count() == accounts);
    CHECK(frame_free_count() == frames);

    // Two domains holding each other keep nothing alive.
    struct domain *a, *b;
    CHECK(domain_new(d, 0, 10, MIB, &a) == VX_OK);
    CHECK(domain_new(d, 0, 10, MIB, &b) == VX_OK);
    uint64_t ha, hb, unused;
    CHECK(handle_install(&d->handles, &a->object, VX_R_MANAGE, &ha) == VX_OK);
    CHECK(handle_install(&d->handles, &b->object, VX_R_MANAGE, &hb) == VX_OK);
    CHECK(object_hold(&b->object));
    CHECK(handle_install(&a->handles, &b->object, VX_R_MANAGE, &unused) == VX_OK);
    CHECK(object_hold(&a->object));
    CHECK(handle_install(&b->handles, &a->object, VX_R_MANAGE, &unused) == VX_OK);
    CHECK(handle_close(&d->handles, ha) == VX_OK);
    drain();
    CHECK(domain_is_dead(a) && !domain_is_dead(b));
    CHECK(handle_close(&d->handles, hb) == VX_OK);
    drain();
    CHECK(account_used(d->account) == used && account_count() == accounts);
}

// Runs the queues a reclaim step at a time and counts them.
static unsigned steps_to_drain(void)
{
    unsigned n = 0;
    while (n < 100000 && object_work(8, 1))
        n++;
    CHECK(!object_work(0, 0));
    return n + 1;
}

// What a large object's end frees, it frees in bounded steps (M01-2 §4.3).
static void test_long_work(void)
{
    boot();
    struct domain *d = first();
    one_life(d); // grows the pools
    uint64_t frames = frame_free_count(), used = account_used(d->account);

    // A page table with a leaf table for each of 200 pages.
    struct pt pt;
    CHECK(pt_init(&pt, d->account) == VX_OK);
    for (int i = 0; i < 200; i++)
        CHECK(pt_map(&pt, USER_BASE + (uint64_t)i * 2 * MIB, 0x1000, PT_READ, PT_NORMAL) == VX_OK);
    unsigned steps = 1;
    uint64_t before = frame_free_count();
    while (!pt_destroy(&pt, SPACE_STEP) && steps < 100) {
        CHECK(frame_free_count() - before == SPACE_STEP);
        before = frame_free_count();
        steps++;
    }
    CHECK(steps >= 4 && !pt.root);
    CHECK(frame_free_count() == frames && account_used(d->account) == used);

    // A full handle table: more frames of entries than one step frees.
    struct handle_table t;
    CHECK(handle_init(&t, &d->object, d->account) == VX_OK);
    uint32_t slot;
    for (int i = 0; i < 10000; i++)
        CHECK(handle_reserve(&t, 1, &slot) == VX_OK);
    CHECK(!handle_destroy(&t, SPACE_STEP));
    CHECK(handle_destroy(&t, SPACE_STEP));
    CHECK(frame_free_count() == frames && account_used(d->account) == used);

    // Memory with many pages, then with a few far apart: many nodes.
    for (int sparse = 0; sparse < 2; sparse++) {
        struct memory *m;
        CHECK(memory_new(d->account, MEMORY_PAGES_MAX, 0, 0, &m) == VX_OK);
        {
            LOCKED(&m->lock);
            for (uint64_t i = 0; i < 600; i++) {
                uint64_t pa;
                CHECK(memory_page(m, sparse ? i << 12 : i, true, &pa) == VX_OK && pa);
            }
        }
        object_drop(&m->object);
        CHECK(steps_to_drain() >= 600 / 64);
        CHECK(frame_free_count() == frames && account_used(d->account) == used);
    }

    // A shrink past nodes that hold nothing takes steps too, and ends.
    struct memory *m;
    CHECK(memory_new(d->account, 0, VX_MEM_RESIZABLE, UINT64_C(1) << 20, &m) == VX_OK);
    struct resize r = {0};
    bool done = false;
    uint64_t old;
    while (!done)
        CHECK(space_resize(m, UINT64_C(1) << 20, &r, &done, &old) == VX_OK);
    {
        LOCKED(&m->lock);
        for (uint64_t i = 0; i < 100; i++) {
            uint64_t pa;
            CHECK(memory_page(m, i << 9, true, &pa) == VX_OK && pa);
        }
    }
    r = (struct resize){0};
    done = false;
    for (steps = 0; !done && steps < 1000; steps++)
        CHECK(space_resize(m, 0, &r, &done, &old) == VX_OK);
    CHECK(done && steps > 20 && steps < 100);
    object_drop(&m->object);
    drain();
    CHECK(frame_free_count() == frames && account_used(d->account) == used);
}

// Every step of creating things under a budget that runs out leaves nothing.
static void test_budget(void)
{
    boot();
    struct domain *d = first();
    one_life(d);
    uint64_t used = account_used(d->account);
    unsigned accounts = account_count();
    for (uint64_t budget = 0; budget < 400 * 1024; budget += 1024) {
        struct domain *c;
        uint32_t status = domain_new(d, 0, 1, budget, &c);
        if (status != VX_OK)
            continue;
        struct memory *m;
        uint64_t va, h;
        if (memory_new(c->account, 40, 0, 0, &m) == VX_OK) {
            if (space_map(&c->space, m, 0, 40, 0, 3, 3, &va) == VX_OK) {
                for (int i = 0; i < 40; i++) {
                    enum fault_result f = space_fault(&c->space, va + (uint64_t)i * PAGE_SIZE, 2);
                    CHECK(f == FAULT_DONE || f == FAULT_NO_MEMORY);
                }
            }
            if (handle_install(&c->handles, &m->object, 0, &h) == VX_OK) {
            }
        }
        domain_kill(c, VX_CAUSE_KILLED, 0);
        drain();
        object_drop(&c->object);
        drain();
        CHECK(account_used(d->account) == used && account_count() == accounts);
    }
}

// A range the kernel owns, outside the frames it gives out: mapped and written,
// and nothing is freed or charged for it when it goes.
static void test_fixed_memory(void)
{
    boot();
    struct domain *d;
    CHECK(domain_first(UINT64_C(16) << 20, &d) == VX_OK);
    uint64_t frames = 0, used = 0;
    // The second round finds the pools and tables there: nothing more may go.
    for (int round = 0; round < 2; round++) {
        struct memory *m;
        CHECK(memory_fixed(d->account, 0x1000, 2, &m) == VX_OK);
        uint64_t va;
        CHECK(space_map(&d->space, m, 0, 2, 0x400000, VX_MAP_READ | VX_MAP_WRITE,
                        VX_MAP_READ | VX_MAP_WRITE, &va) == VX_OK);
        CHECK(space_fault(&d->space, va + PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
        CHECK(host_translate(d->space.pt.root, va + PAGE_SIZE, PT_WRITE) == 0x2000);
        uint64_t at = va, pages = 2;
        CHECK(space_unmap(&d->space, &at, &pages) == VX_OK);
        object_drop(&m->object);
        drain();
        if (!round) {
            frames = frame_free_count();
            used = account_used(d->account);
        }
    }
    CHECK(frame_free_count() == frames && account_used(d->account) == used);
}

// What one memory held is not seen in the next.
static void test_zeroed(void)
{
    boot();
    struct domain *d = first();
    static const uint8_t secret[PAGE_SIZE] = {[0 ... PAGE_SIZE - 1] = 0x5A};
    static uint8_t back[PAGE_SIZE];
    for (int round = 0; round < 3; round++) {
        struct memory *m;
        CHECK(memory_new(d->account, 64, 0, 0, &m) == VX_OK);
        uint64_t va;
        CHECK(space_map(&d->space, m, 0, 64, 0, 3, 3, &va) == VX_OK);
        for (int i = 0; i < 64; i++) {
            uint64_t at = va + (uint64_t)i * PAGE_SIZE;
            CHECK(space_copy_in(&d->space, back, at, sizeof back) == VX_OK);
            unsigned dirty = 0;
            for (unsigned k = 0; k < PAGE_SIZE; k++)
                dirty |= back[k];
            CHECK(!dirty);
            CHECK(space_copy_out(&d->space, at, secret, sizeof secret) == VX_OK);
        }
        uint64_t at = va, pages = 64;
        while (pages)
            CHECK(space_unmap(&d->space, &at, &pages) == VX_OK);
        object_drop(&m->object);
        drain();
    }
}

// The kernel's copies take only what the program itself could reach.
static void test_uaccess(void)
{
    boot();
    struct domain *d = first();
    struct space *s = &d->space;
    struct memory *m;
    CHECK(memory_new(d->account, 3, 0, 0, &m) == VX_OK);
    uint64_t va;
    CHECK(space_map(s, m, 0, 3, 0, 3, 3, &va) == VX_OK);
    uint8_t bytes[2 * PAGE_SIZE] = {0};
    // Unaligned, over a boundary.
    CHECK(space_copy_out(s, va + 1, bytes, PAGE_SIZE) == VX_OK);
    // A hole in the middle.
    uint64_t at = va + PAGE_SIZE, pages = 1;
    CHECK(space_unmap(s, &at, &pages) == VX_OK);
    CHECK(space_copy_out(s, va + PAGE_SIZE - 8, bytes, PAGE_SIZE + 16) == VX_INVALID);
    CHECK(space_copy_in(s, bytes, va + PAGE_SIZE - 8, PAGE_SIZE + 16) == VX_INVALID);
    // Kernel addresses, the end of the window, and ranges that wrap.
    CHECK(space_copy_in(s, bytes, UINT64_C(0xFFFFFFC000080000), 8) == VX_INVALID);
    CHECK(space_copy_out(s, UINT64_C(0xFFFF800000000000), bytes, 8) == VX_INVALID);
    CHECK(space_copy_in(s, bytes, USER_END - 4, 8) == VX_INVALID);
    CHECK(space_copy_in(s, bytes, UINT64_MAX - 7, 16) == VX_INVALID);
    CHECK(space_copy_in(s, bytes, va, SIZE_MAX) == VX_INVALID);
    object_drop(&m->object);
}

// A frame is published again whenever something could have written it since.
static void test_republish(void)
{
    boot();
    struct domain *d = first();
    struct space *s = &d->space;
    struct memory *m;
    CHECK(memory_new(d->account, 1, VX_MEM_EXEC, 0, &m) == VX_OK);
    const unsigned rw = VX_MAP_READ | VX_MAP_WRITE, rx = VX_MAP_READ | VX_MAP_EXEC;
    uint64_t code, alias, at, pages;
    CHECK(space_map(s, m, 0, 1, 0, rw, 7, &code) == VX_OK);
    CHECK(space_fault(s, code, VX_MAP_WRITE) == FAULT_DONE);
    CHECK(space_map(s, m, 0, 1, 0, rw, rw, &alias) == VX_OK);
    host_published = 0;
    at = code, pages = 1;
    CHECK(space_protect(s, &at, &pages, rx) == VX_OK && host_published == 1);
    // Written again through the alias, then protected a second time.
    CHECK(space_copy_out(s, alias, "x", 1) == VX_OK);
    at = code, pages = 1;
    CHECK(space_protect(s, &at, &pages, rx) == VX_OK && host_published == 2);
    // Map writable, write, unmap; then a fresh executable mapping.
    at = alias, pages = 1;
    CHECK(space_unmap(s, &at, &pages) == VX_OK);
    at = code, pages = 1;
    CHECK(space_unmap(s, &at, &pages) == VX_OK);
    CHECK(space_map(s, m, 0, 1, 0, rw, rw, &alias) == VX_OK);
    CHECK(space_copy_out(s, alias, "y", 1) == VX_OK);
    at = alias, pages = 1;
    CHECK(space_unmap(s, &at, &pages) == VX_OK);
    host_published = 0;
    CHECK(space_map(s, m, 0, 1, 0, rx, rx, &code) == VX_OK);
    CHECK(space_fault(s, code, VX_MAP_EXEC) == FAULT_DONE && host_published == 1);
    object_drop(&m->object);
}

// Taking locks against their order stops the machine.
static void test_lock_order(void)
{
    static struct lock low = LOCK_INIT(RANK_MEMORY), high = LOCK_INIT(RANK_DOMAIN);
    fflush(nullptr);
    pid_t child = fork();
    if (child == 0) {
        if (!freopen("/dev/null", "w", stderr))
            _exit(0);
        lock_acquire(&low);
        lock_acquire(&high);
        _exit(0);
    }
    int status = 0;
    CHECK(child > 0 && waitpid(child, &status, 0) == child);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
}

int main(void)
{
    test_lock_order();
    test_zeroed();
    test_uaccess();
    test_republish();
    test_fixed_memory();
    test_frames();
    test_runs();
    test_accounts();
    test_handles();
    test_space();
    test_resize();
    test_long_work();
    test_domains();
    test_walk_unmapped(false);
    test_walk_unmapped(true);
    test_asid_rollover();
    test_budget();
    return TEST_RESULT();
}
