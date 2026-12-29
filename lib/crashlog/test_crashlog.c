// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <rt/test.h>
#include <crashlog/crashlog.h>

#define S 1000000000ull

static struct crash_store store;
static char arena[64 * 1024];

static struct crash_event fault(const char *program, uint64_t offset, uint64_t time,
                                const char *body)
{
    return (struct crash_event){
        .program = program,
        .exception = "page fault",
        .object = "lib/x.so",
        .offset = offset,
        .pc = 0x1000 + offset,
        .address = 0x8,
        .pid = 4,
        .tid = 5,
        .time = time,
        .body = body,
        .body_length = strlen(body),
    };
}

static uint64_t add(const char *program, uint64_t offset, uint64_t time, const char *body)
{
    struct crash_event e = fault(program, offset, time, body);
    return crash_add(&store, &e);
}

static bool body_is(uint64_t number, const char *body)
{
    const struct crash_record *r = crash_find(&store, number);
    return r && r->body_length == strlen(body) &&
           !memcmp(crash_body(&store, r), body, r->body_length);
}

static void test_merge(void)
{
    crash_store_init(&store, arena, sizeof arena);
    uint64_t a = add("net", 16, 100 * S, "first\n");
    CHECK(a == 1 && add("net", 16, 105 * S, "second\n") == a);
    // The window runs from the last time it was seen.
    CHECK(add("net", 16, 115 * S, "third\n") == a);
    const struct crash_record *r = crash_find(&store, a);
    CHECK(r->count == 3 && r->first_time == 100 * S && r->last_time == 115 * S);
    CHECK(body_is(a, "first\n"));
    CHECK(add("net", 16, 126 * S, "") != a); // too long after
    CHECK(add("fs", 16, 126 * S, "") == 3 && add("net", 20, 126 * S, "") == 4);
    struct crash_event e = fault("net", 16, 126 * S, "");
    e.exception = "undefined";
    CHECK(crash_add(&store, &e) == 5);
    e = fault("net", 16, 126 * S, "");
    e.object = "net";
    CHECK(crash_add(&store, &e) == 6);
    e = fault("net", 16, 126 * S, "");
    e.kind = CRASH_KERNEL;
    CHECK(crash_add(&store, &e) == 7);
    e = fault("net", 16, 126 * S, "");
    e.pc = 0x9999; // where it is loaded does not matter
    CHECK(crash_add(&store, &e) == 2);
}

static void test_keep(void)
{
    crash_store_init(&store, arena, sizeof arena);
    for (unsigned i = 0; i < CRASH_RECORDS; i++)
        CHECK(add("p", i, (i + 1) * S, "b") == i + 1);
    // Seen again, the first is no longer the oldest.
    CHECK(add("p", 0, 8 * S, "b") == 1);
    CHECK(add("p", 100, 90 * S, "new") == CRASH_RECORDS + 1);
    CHECK(store.count == CRASH_RECORDS && crash_find(&store, 1) && !crash_find(&store, 2));
    CHECK(body_is(CRASH_RECORDS + 1, "new") && body_is(3, "b"));

    // The arena bounds it too: records and text together.
    static char body[4000];
    memset(body, 'x', sizeof body - 1);
    crash_store_init(&store, arena, 3 * (sizeof(struct crash_record) + sizeof body));
    for (unsigned i = 0; i < 10; i++) {
        body[0] = (char)('a' + i);
        add("p", i, (i + 1) * S, body);
    }
    CHECK(store.count == 3 && crash_find(&store, 8) && !crash_find(&store, 7));
    for (unsigned n = 8; n <= 10; n++) {
        const struct crash_record *r = crash_find(&store, n);
        CHECK(*crash_body(&store, r) == 'a' + (int)n - 1);
    }
    CHECK(store.used == 3 * (sizeof body - 1));
    // One too big for all of it is cut.
    static char huge[sizeof arena];
    memset(huge, 'y', sizeof huge - 1);
    uint64_t n = add("big", 1, 99 * S, huge);
    CHECK(store.count == 1 &&
          crash_find(&store, n)->body_length == store.size - sizeof(struct crash_record));
}

static void test_restore_and_format(void)
{
    crash_store_init(&store, arena, sizeof arena);
    struct crash_event e = fault("a b", 16, 100 * S, "0 0x1010 lib/x.so+0x10\n");
    CHECK(crash_restore(&store, 9, 2, &e));
    CHECK(!crash_restore(&store, 9, 1, &e) && !crash_restore(&store, 0, 1, &e));
    // A fault like it, after the recorder restarted, merges.
    e.time = 104 * S;
    CHECK(crash_add(&store, &e) == 9 && crash_find(&store, 9)->count == 3);
    CHECK(add("other", 1, 104 * S, "") == 10);
    e = fault("old", 1, S, "");
    CHECK(crash_restore(&store, 3, 1, &e) && store.record[0].number == 3);

    static const char want[] = "crash=user pid=4 tid=5 program='a b' time=104000000000 count=3"
                               " exception='page fault' address=0x8 pc=0x1010"
                               " object=lib/x.so offset=0x10\n0 0x1010 lib/x.so+0x10\n";
    char out[512];
    size_t n = crash_format(&store, crash_find(&store, 9), out, sizeof out);
    CHECK(n == sizeof want - 1 && !memcmp(out, want, n));
    memset(out, '!', sizeof out);
    CHECK(crash_format(&store, crash_find(&store, 9), out, 20) == n);
    CHECK(!memcmp(out, want, 20) && out[20] == '!');
}

int main(void)
{
    test_merge();
    test_keep();
    test_restore_and_format();
    return TEST_RESULT();
}
