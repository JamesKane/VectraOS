// SPDX-License-Identifier: BSD-2-Clause
// What the kernel tells the launcher: that a domain ended, and faults (system
// §7.3, kernel §4.3). A faulting thread waits in the kernel while its registers,
// backtrace and code map are recorded; then its domain ends with 0x46.
#include "internal.h"
#include "push.h"

#if defined(__aarch64__)
typedef struct vx_regs_arm64 regs_t;
#else
typedef struct vx_regs_amd64 regs_t;
#endif

enum { FRAMES = 32, BODY_MAX = 4096 };

void fault_answer(struct unit *unit, uint64_t code)
{
    const struct vx_msg end = {
        .tag = VX_VERDICT_END_DOMAIN, .words = 1, .word = {code ? code : SUPER_FAULT_CODE}};
    if (vx_reply(&unit->fault_token, &end) != VX_OK && unit->fault_token.value)
        vx_token_drop(&unit->fault_token);
}

static const char *fault_name(uint64_t kind)
{
    switch (kind) {
    case VX_FAULT_UNMAPPED:
        return "unmapped";
    case VX_FAULT_PERMISSION:
        return "permission";
    case VX_FAULT_BUS:
        return "bus";
    case VX_FAULT_PAGER:
        return "pager";
    case VX_FAULT_NO_MEMORY:
        return "no-memory";
    default:
        return "fault";
    }
}

struct body {
    size_t length;
    char text[BODY_MAX];
};

[[gnu::format(printf, 2, 3)]] static void add(struct body *b, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (b->length < sizeof b->text) {
        size_t n = vx_vsnprintf(b->text + b->length, sizeof b->text - b->length, fmt, ap);
        b->length = n < sizeof b->text - b->length ? b->length + n : sizeof b->text;
    }
    va_end(ap);
}

// Where the program's code is: what the launch and ld listed in its status page
// (<urt/startup.h>). It is the program's to have written: bounded here.
struct map {
    struct vx_object object[VX_OBJECTS];
    unsigned count;
};

static void code_map(struct handle status, struct map *map)
{
    map->count = 0;
    uint64_t at = 0;
    if (!status.value || vx_map(vx_self(), status, 0, PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        return;
    const volatile struct vx_status_page *page = (const void *)(uintptr_t)at;
    uint32_t n = page->object_count;
    for (uint32_t i = 0; i < n && i < VX_OBJECTS; i++) {
        struct vx_object *o = &map->object[map->count++];
        memcpy(o, (const void *)&page->object[i], sizeof *o);
        o->name[VX_OBJECT_NAME - 1] = '\0';
        for (char *c = o->name; *c; c++) {
            if (*c <= ' ' || *c > '~') // one word of a line
                *c = '?';
        }
    }
    vx_unmap(vx_self(), at, PAGE);
}

static const struct vx_object *in_code(const struct map *map, uint64_t at, uint64_t *offset)
{
    for (unsigned i = 0; i < map->count; i++) {
        const struct vx_object *o = &map->object[i];
        uint64_t from = o->base + o->offset;
        if (at >= from && at - from < o->size) {
            *offset = at - o->base;
            return o;
        }
    }
    return nullptr;
}

static void frame(struct body *b, const struct map *map, unsigned i, uint64_t at)
{
    uint64_t offset;
    const struct vx_object *o = in_code(map, at, &offset);
    if (o)
        add(b, "%u 0x%llx %s+0x%llx\n", i, (unsigned long long)at, o->name,
            (unsigned long long)offset);
    else
        add(b, "%u 0x%llx ?\n", i, (unsigned long long)at);
}

static void registers(struct body *b, const regs_t *r)
{
#if defined(__aarch64__)
    for (unsigned i = 0; i < 31; i++)
        add(b, "x%u=%llx%c", i, (unsigned long long)r->x[i], i % 4 == 3 ? '\n' : ' ');
    add(b, "\nsp=%llx pc=%llx pstate=%llx\n", (unsigned long long)r->sp, (unsigned long long)r->pc,
        (unsigned long long)r->pstate);
#else
    add(b, "rax=%llx rbx=%llx rcx=%llx rdx=%llx\nrsi=%llx rdi=%llx rbp=%llx rsp=%llx\n",
        (unsigned long long)r->rax, (unsigned long long)r->rbx, (unsigned long long)r->rcx,
        (unsigned long long)r->rdx, (unsigned long long)r->rsi, (unsigned long long)r->rdi,
        (unsigned long long)r->rbp, (unsigned long long)r->rsp);
    for (unsigned i = 0; i < 8; i++)
        add(b, "r%u=%llx%c", i + 8, (unsigned long long)r->r8_to_r15[i], i % 4 == 3 ? '\n' : ' ');
    add(b, "rip=%llx rflags=%llx\n", (unsigned long long)r->rip, (unsigned long long)r->rflags);
#endif
}

// Registers, then the chain of frame records (vx builds with frame pointers).
static void unwind(struct body *b, const struct map *map, struct handle thread, uint64_t pc)
{
    struct handle stop = {};
    regs_t regs = {};
    enum vx_status status = vx_debug_stop(thread, &stop);
    for (unsigned i = 0; status == VX_OK && i < 1000; i++) {
        status = vx_debug_get_regs(stop, &regs);
        if (status != VX_BUSY)
            break;
        vx_yield();
        status = VX_OK;
    }
    add(b, "[registers]\n");
    if (status == VX_OK)
        registers(b, &regs);
    add(b, "[backtrace]\n");
    frame(b, map, 0, pc);
#if defined(__aarch64__)
    uint64_t fp = regs.x[29];
#else
    uint64_t fp = regs.rbp;
#endif
    for (unsigned i = 1; status == VX_OK && i < FRAMES && fp && !(fp % 8); i++) {
        uint64_t record[2] = {};
        if (vx_debug_read(stop, fp, record, 2) != VX_OK || !record[1])
            break;
        frame(b, map, i, record[1]);
        if (record[0] <= fp) // a stack goes one way
            break;
        fp = record[0];
    }
    if (stop.value)
        vx_close(&stop);
}

static void record(const char *program, uint64_t pid, struct handle status, const struct vx_msg *m,
                   struct handle thread)
{
    static struct body b;
    static struct map map;
    b.length = 0;
    code_map(status, &map);
    uint64_t pc = m->word[3], offset = 0;
    unwind(&b, &map, thread, pc);
    add(&b, "[objects]\n");
    for (unsigned i = 0; i < map.count; i++) {
        const struct vx_object *o = &map.object[i];
        add(&b, "0x%llx 0x%llx r-x 0x%llx %s\n", (unsigned long long)(o->base + o->offset),
            (unsigned long long)o->size, (unsigned long long)o->file_offset, o->name);
    }
    const struct vx_object *at = in_code(&map, pc, &offset);
    uint64_t number = crash_add(&L.crash, &(struct crash_event){
                                              .kind = CRASH_USER,
                                              .program = program,
                                              .exception = fault_name(m->word[1]),
                                              .object = at ? at->name : "?",
                                              .offset = at ? offset : pc,
                                              .pc = pc,
                                              .address = m->word[2],
                                              .pid = pid,
                                              .tid = m->word[0],
                                              .time = launcher_now(),
                                              .body = b.text,
                                              .body_length = b.length,
                                          });
    vx_print("launcher: %s: %s at 0x%llx, crash %llu", program, fault_name(m->word[1]),
             (unsigned long long)m->word[2], (unsigned long long)number);
    tree_crash_add(number);
}

static void end_domain(struct reply_token *token)
{
    const struct vx_msg end = {
        .tag = VX_VERDICT_END_DOMAIN, .words = 1, .word = {SUPER_FAULT_CODE}};
    if (vx_reply(token, &end) != VX_OK && token->value)
        vx_token_drop(token);
}

static void fault(struct vx_incoming *in)
{
    struct handle thread = {};
    if (in->msg.handles == 1 && in->msg.words >= 1)
        thread.value = in->msg.word[in->msg.words - 1];
    unsigned u = in->cookie & 0xffff;
    uint32_t instance = (uint32_t)(in->cookie >> 16);
    struct child *c = in->cookie & COOKIE_CHILD ? child_of(in->cookie) : nullptr;
    struct unit *unit = !(in->cookie & COOKIE_CHILD) && u < L.units ? &L.unit[u] : nullptr;
    if (unit && unit->instance == instance && !unit->faulted) {
        unit->faulted = true;
        record(unit->m->program, unit->pid, unit->status, &in->msg, thread);
        unit->fault_token = vx_token_keep(&in->token);
        super_faulted(&L.super, launcher_now(), (int)u, instance);
    } else {
        // A child has no policy; else another thread of one already recorded,
        // or of one that is gone.
        if (c && !c->faulted) {
            c->faulted = true;
            record(c->name, c->pid, c->status, &in->msg, thread);
        }
        end_domain(&in->token);
    }
    if (thread.value)
        vx_close(&thread);
}

static void ended(unsigned u, uint32_t instance)
{
    struct unit *unit = u < L.units ? &L.unit[u] : nullptr;
    if (!unit || unit->instance != instance || !unit->domain.value)
        return;
    struct vx_domain_status s = {};
    if (vx_domain_info(unit->domain, &s) != VX_OK || s.cause == VX_CAUSE_LIVE)
        return;
    super_ended(&L.super, launcher_now(), (int)u, instance, s.code,
                s.cause == VX_CAUSE_EXIT    ? SUPER_EXIT
                : s.cause == VX_CAUSE_FAULT ? SUPER_FAULT
                                            : SUPER_KILLED);
}

void kernel_ready(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    for (unsigned n = 0; n < 16; n++) {
        VX_INCOMING(in);
        if (vx_recv(L.kernel, &in, 1, 0) != VX_OK)
            break;
        if (in.token.value && in.msg.tag == VX_TAG_FAULT) {
            fault(&in);
        } else if (in.msg.tag == VX_TAG_DOMAIN_GONE && in.cookie & COOKIE_CHILD) {
            struct child *c = child_of(in.cookie);
            if (c) {
                push_child_ended(c);
                child_ended(c);
            }
        } else if (in.msg.tag == VX_TAG_DOMAIN_GONE) {
            ended(in.cookie & 0xffff, (uint32_t)(in.cookie >> 16));
        }
        if (in.token.value)
            vx_token_drop(&in.token);
    }
    launcher_pump();
}
