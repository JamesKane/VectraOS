// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <rt/format.h>
#include <textrec/textrec.h>
#include <crashlog/crashlog.h>

void crash_store_init(struct crash_store *s, char *arena, size_t size)
{
    *s = (struct crash_store){.arena = arena, .size = size, .next = 1};
}

// Copies what fits of a name; a newline cannot be written in a record.
static void set(char *out, size_t size, const char *from)
{
    size_t i = 0;
    for (; from[i] && i < size - 1; i++)
        out[i] = from[i] == '\n' ? ' ' : from[i];
    out[i] = '\0';
}

const char *crash_body(const struct crash_store *s, const struct crash_record *r)
{
    return s->arena + r->body_at;
}

static void evict(struct crash_store *s)
{
    unsigned oldest = 0;
    for (unsigned i = 1; i < s->count; i++) {
        if (s->record[i].last_time < s->record[oldest].last_time)
            oldest = i;
    }
    size_t at = s->record[oldest].body_at, n = s->record[oldest].body_length;
    memmove(s->arena + at, s->arena + at + n, s->used - at - n);
    s->used -= n;
    for (unsigned i = 0; i < s->count; i++) {
        if (s->record[i].body_at > at)
            s->record[i].body_at -= n;
    }
    memmove(&s->record[oldest], &s->record[oldest + 1],
            (s->count - oldest - 1) * sizeof s->record[0]);
    s->count--;
}

static void insert(struct crash_store *s, uint64_t number, uint32_t count,
                   const struct crash_event *e)
{
    // What one record may hold: the arena, less its own struct.
    size_t fixed = sizeof(struct crash_record);
    size_t length = e->body_length;
    size_t most = s->size > fixed ? s->size - fixed : 0;
    if (length > most)
        length = most;
    while (s->count &&
           (s->count == CRASH_RECORDS || (s->count + 1) * fixed + s->used + length > s->size))
        evict(s);
    unsigned at = s->count;
    while (at && s->record[at - 1].number > number)
        at--;
    memmove(&s->record[at + 1], &s->record[at], (s->count - at) * sizeof s->record[0]);
    struct crash_record *r = &s->record[at];
    *r = (struct crash_record){
        .number = number,
        .kind = e->kind,
        .count = count,
        .offset = e->offset,
        .pc = e->pc,
        .address = e->address,
        .pid = e->pid,
        .tid = e->tid,
        .first_time = e->time,
        .last_time = e->time,
        .body_at = s->used,
        .body_length = length,
    };
    set(r->program, sizeof r->program, e->program);
    set(r->exception, sizeof r->exception, e->exception);
    set(r->object, sizeof r->object, e->object);
    if (length)
        memcpy(s->arena + s->used, e->body, length);
    s->used += length;
    s->count++;
    if (number >= s->next)
        s->next = number + 1;
}

static bool same(const struct crash_record *r, const struct crash_event *e)
{
    char program[CRASH_PROGRAM_MAX], exception[CRASH_EXCEPTION_MAX], object[CRASH_OBJECT_MAX];
    set(program, sizeof program, e->program);
    set(exception, sizeof exception, e->exception);
    set(object, sizeof object, e->object);
    return r->kind == e->kind && r->offset == e->offset && !strcmp(r->program, program) &&
           !strcmp(r->exception, exception) && !strcmp(r->object, object);
}

uint64_t crash_add(struct crash_store *s, const struct crash_event *e)
{
    for (unsigned i = s->count; i-- > 0;) {
        struct crash_record *r = &s->record[i];
        if (same(r, e) && e->time >= r->last_time && e->time - r->last_time <= CRASH_MERGE_WINDOW) {
            r->count += r->count != UINT32_MAX;
            r->last_time = e->time;
            return r->number;
        }
    }
    uint64_t number = s->next;
    insert(s, number, 1, e);
    return number;
}

bool crash_restore(struct crash_store *s, uint64_t number, uint32_t count,
                   const struct crash_event *e)
{
    if (!number || crash_find(s, number))
        return false;
    insert(s, number, count, e);
    return true;
}

const struct crash_record *crash_find(const struct crash_store *s, uint64_t number)
{
    for (unsigned i = 0; i < s->count; i++) {
        if (s->record[i].number == number)
            return &s->record[i];
    }
    return nullptr;
}

struct out {
    char *at;
    size_t size, length;
};

static void put(struct out *o, const char *text, size_t n)
{
    if (o->length < o->size)
        memcpy(o->at + o->length, text, n < o->size - o->length ? n : o->size - o->length);
    o->length += n;
}

static void put_word(struct out *o, const char *name, const char *value)
{
    put(o, name, strlen(name));
    char quoted[2 * CRASH_PROGRAM_MAX + 2];
    put(o, quoted, textrec_quote(quoted, sizeof quoted, value, strlen(value)));
}

size_t crash_format(const struct crash_store *s, const struct crash_record *r, char *text,
                    size_t size)
{
    struct out o = {text, size, 0};
    char numbers[256];
    put(&o, r->kind == CRASH_KERNEL ? "crash=kernel" : "crash=user",
        r->kind == CRASH_KERNEL ? 12 : 10);
    size_t n = vx_snprintf(numbers, sizeof numbers, " pid=%llu tid=%llu",
                           (unsigned long long)r->pid, (unsigned long long)r->tid);
    put(&o, numbers, n);
    put_word(&o, " program=", r->program);
    n = vx_snprintf(numbers, sizeof numbers, " time=%llu count=%u",
                    (unsigned long long)r->last_time, r->count);
    put(&o, numbers, n);
    put_word(&o, " exception=", r->exception);
    n = vx_snprintf(numbers, sizeof numbers, " address=0x%llx pc=0x%llx",
                    (unsigned long long)r->address, (unsigned long long)r->pc);
    put(&o, numbers, n);
    put_word(&o, " object=", r->object);
    n = vx_snprintf(numbers, sizeof numbers, " offset=0x%llx\n", (unsigned long long)r->offset);
    put(&o, numbers, n);
    put(&o, crash_body(s, r), r->body_length);
    return o.length;
}
