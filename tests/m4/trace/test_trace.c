// SPDX-License-Identifier: BSD-2-Clause
// Rings are reused when a thread ends, a thread with none is counted, a name's
// id is never 0, and a damaged region is refused (F-system-109 to -111).
#include <rt/test.h>
#include <string.h>
#include <trace/trace.h>

static uint8_t memory[1 << 17];

static struct trace_region make(uint32_t rings, size_t strings)
{
    memset(memory, 0, sizeof memory);
    struct trace_region r = {};
    CHECK(trace_region_create(&r, memory, sizeof memory, rings, 16, strings, 1000, 7));
    return r;
}

static void test_reuse_and_refusal(void)
{
    struct trace_region r = make(2, 64);
    struct trace_header *h = (void *)memory;
    struct trace_thread a, b, c;
    CHECK(!trace_on(&(struct trace_thread){}, TRACE_APP));
    CHECK(trace_thread_begin(&a, &r, UINT64_C(0x500000001)));
    CHECK(trace_thread_begin(&b, &r, 2));
    CHECK(!trace_thread_begin(&c, &r, 3) && atomic_load(&h->refused) == 1);
    trace_counter(&c, TRACE_APP, 1, 1); // no ring: nothing
    trace_counter(&a, TRACE_APP, 1, 1); // off: nothing
    trace_region_categories(&r, TRACE_APP | TRACE_MARKS);
    trace_mark(&a, "first");
    trace_thread_end(&a);
    CHECK(trace_thread_begin(&c, &r, 3) && c.index == 0);
    trace_mark(&c, "second");
    // Both owners' records, in order, each with its own thread.
    struct ring_reader rd;
    struct trace_record got;
    CHECK(trace_ring_read(&r, 0, &rd));
    CHECK(ring_read(&rd, &got) && got.kind == TRACE_MARK && got.tid == 1);
    CHECK(!memcmp(&got.a, "first", 6));
    uint64_t first = got.time;
    CHECK(ring_read(&rd, &got) && got.tid == 3 && !memcmp(&got.a, "second", 7));
    CHECK(got.time >= first && !ring_read(&rd, &got));
    CHECK(atomic_load(&h->rings_claimed) == 2 && h->counter_hz == 1000);
}

static void test_names(void)
{
    struct trace_region r = make(1, 1);
    uint32_t first = trace_intern(&r, "draw", 4);
    CHECK(first == 1);
    char name[8];
    CHECK(trace_name(&r, first, name, sizeof name) == 4 && !memcmp(name, "draw", 4));
    CHECK(!trace_name(&r, 0, name, sizeof name) && !trace_name(&r, 2, name, sizeof name));
    CHECK(!trace_name(&r, UINT32_MAX - 2, name, sizeof name));
    unsigned made = 0;
    while (made < 1000 && trace_intern(&r, "name", 4))
        made++;
    CHECK(made == 4096 / 8 - 1); // full: 0, never another's id
}

static void test_damage(void)
{
    struct trace_region r = make(2, 64), opened;
    CHECK(trace_region_open(&opened, memory, sizeof memory) && opened.ring_count == 2);
    CHECK(!trace_region_open(&opened, memory, 8192));
    struct trace_header *h = (void *)memory;
    h->ring_count = 1000;
    CHECK(!trace_region_open(&opened, memory, sizeof memory));
    h->ring_count = 2;
    h->strings_size = UINT64_MAX - 4095;
    CHECK(!trace_region_open(&opened, memory, sizeof memory));
    h->strings_size = 4096;
    h->strings_used = UINT64_MAX;
    CHECK(!trace_intern(&r, "x", 1));
    struct ring_reader rd;
    CHECK(!trace_ring_read(&r, 2, &rd));
}

int main(void)
{
    test_reuse_and_refusal();
    test_names();
    test_damage();
    return TEST_RESULT();
}
