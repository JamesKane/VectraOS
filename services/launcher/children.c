// SPDX-License-Identifier: BSD-2-Clause
// The programs that services and their programs launch and register (system
// §7.3), and notes and `kill` for any process /proc lists.
#include "internal.h"

static uint64_t cookie_of(const struct child *c)
{
    return COOKIE_CHILD | (uint64_t)c->serial << 16 | (uint64_t)(c - L.child);
}

struct child *child_of(uint64_t cookie)
{
    unsigned i = cookie & 0xffff;
    if (i >= CHILDREN_MAX || !L.child[i].used || cookie_of(&L.child[i]) != cookie)
        return nullptr;
    return &L.child[i];
}

static void close_if(struct handle *h)
{
    if (h->value)
        vx_close(h);
}

// What a program hands over to be mapped, written and raised here is checked
// first: the launcher's one loop must not wait for its pager or fault on it.
static bool may_keep(struct handle status, struct handle notes)
{
    struct vx_info_result signal;
    return (!status.value || vx_memory_steady(status, 1, VX_MEM_EAGER)) &&
           (!notes.value || (vx_info(notes, &signal) == VX_OK && signal.kind == VX_KIND_SIGNAL));
}

enum node_error child_add(int unit, const char *name, struct handle domain, struct handle status,
                          struct handle notes)
{
    struct child *c = nullptr;
    for (unsigned i = 0; i < CHILDREN_MAX && !c; i++) {
        if (!L.child[i].used)
            c = &L.child[i];
    }
    enum node_error result = !may_keep(status, notes) ? NODE_ERROR_INVALID
                             : c                      ? NODE_OK
                                                      : NODE_ERROR_NO_SPACE;
    if (!result) {
        *c = (struct child){.used = true,
                            .unit = unit,
                            .serial = ++L.next_child,
                            .domain = domain,
                            .status = status,
                            .notes = notes};
        for (unsigned i = 0; i + 1 < sizeof c->name && name[i]; i++)
            c->name[i] = name[i];
        // Both need the rights of the handle: one that may not is refused.
        if (vx_fault_bind(domain, L.kernel, cookie_of(c)) != VX_OK ||
            vx_domain_watch(domain, L.kernel, cookie_of(c)) != VX_OK) {
            c->used = false;
            result = NODE_ERROR_DENIED;
        }
    }
    if (result) {
        close_if(&domain);
        close_if(&status);
        close_if(&notes);
        return result;
    }
    c->pid = ++L.next_pid;
    tree_child_add(c);
    return NODE_OK;
}

void child_ended(struct child *c)
{
    if (c->dir)
        nodetree_remove(c->dir);
    close_if(&c->domain);
    close_if(&c->status);
    close_if(&c->notes);
    *c = (struct child){};
}

// The unit or child of a ref that lives, as what a note or a kill needs.
struct process {
    struct handle domain, status, notes;
    int group; // the leader's unit, -1: itself alone
    bool hardware;
};

static bool process_of(int ref, struct process *out)
{
    if (ref >= REF_CHILD) {
        struct child *c = &L.child[ref - REF_CHILD];
        *out = (struct process){c->domain, c->status, c->notes, c->unit, false};
        return c->used;
    }
    struct unit *unit = &L.unit[ref];
    *out = (struct process){unit->domain, unit->status, unit->notes, ref,
                            manifest_has(unit->m, MANIFEST_RES_MMIO)};
    return unit->domain.value;
}

enum node_error ref_kill(int ref)
{
    struct process p;
    if (!process_of(ref, &p))
        return NODE_ERROR_NOT_FOUND;
    return vx_domain_kill(p.domain, 1) == VX_OK ? NODE_OK : NODE_ERROR_DENIED;
}

static enum node_error note_one(const struct process *p, const char *text, size_t n)
{
    // The hardware service is never simply killed (§7.3).
    if (p->hardware && !vx_note_handled(vx_self(), p->status))
        return NODE_ERROR_DENIED;
    enum vx_status status = vx_note_post(vx_self(), p->domain, p->status, p->notes, text, n);
    return status == VX_OK            ? NODE_OK
           : status == VX_WOULD_BLOCK ? NODE_ERROR_NO_SPACE
                                      : NODE_ERROR_DENIED;
}

enum node_error ref_note(int ref, const char *text, size_t n, bool group)
{
    struct process p;
    if (!process_of(ref, &p))
        return NODE_ERROR_NOT_FOUND;
    if (!group || p.group < 0)
        return note_one(&p, text, n);
    // Every member is sent it; the first that could not take it is told of.
    enum node_error first = NODE_OK;
    struct process member;
    for (int i = -1; i < CHILDREN_MAX; i++) {
        int at = i < 0 ? p.group : REF_CHILD + i;
        if (!process_of(at, &member) || member.group != p.group)
            continue;
        enum node_error e = note_one(&member, text, n);
        first = first ? first : e;
    }
    return first;
}
