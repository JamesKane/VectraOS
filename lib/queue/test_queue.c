// SPDX-License-Identifier: BSD-2-Clause
// Classes, order, lost and the backlog (system §3.3, desktop §3.2).
#include <queue/queue.h>
#include <rt/test.h>
#include <string.h>

static uint8_t area[QUEUE_AREA] __attribute__((aligned(8)));
static struct queue_producer p;
static struct queue_consumer c;
static struct queue_event e;

static void fresh(void)
{
    memset(area, 0, sizeof area);
    queue_create(area);
    CHECK(queue_producer_attach(&p, area, sizeof area));
    CHECK(queue_consumer_attach(&c, area, sizeof area));
}

static enum queue_status edge(uint32_t number, size_t size)
{
    uint8_t data[QUEUE_EVENT_MAX + 8] = {};
    memcpy(data, &number, 4);
    data[size ? size - 1 : 0] |= 0;
    bool ring;
    return queue_post_edge(&p, data, size, number, &ring);
}

static enum queue_status state(unsigned key, uint32_t value)
{
    bool ring;
    return queue_post_state(&p, key, &value, 4, value, &ring);
}

static bool next(enum queue_kind kind, unsigned key, uint32_t value)
{
    if (!queue_next(&c, &e) || e.kind != kind || (kind == QUEUE_STATE && e.key != key))
        return false;
    uint32_t got = 0;
    if (e.size >= 4)
        memcpy(&got, e.data, 4);
    return kind == QUEUE_LOST || got == value;
}

static void test_order_and_latest(void)
{
    fresh();
    CHECK(!queue_next(&c, &e));
    CHECK(edge(1, 4) == QUEUE_OK && state(0, 10) == QUEUE_OK && edge(2, 4) == QUEUE_OK);
    CHECK(state(0, 11) == QUEUE_OK && state(1, 20) == QUEUE_OK);
    CHECK(next(QUEUE_EDGE, 0, 1) && next(QUEUE_STATE, 0, 11) && next(QUEUE_EDGE, 0, 2) &&
          next(QUEUE_STATE, 1, 20) && !queue_next(&c, &e));
    // Taken: the next value gets an entry of its own.
    CHECK(state(0, 12) == QUEUE_OK && next(QUEUE_STATE, 0, 12) && !queue_next(&c, &e));
    CHECK(state(QUEUE_STATES, 1) == QUEUE_TOO_BIG && edge(1, QUEUE_EVENT_MAX + 8) == QUEUE_TOO_BIG);
}

static void test_lost(void)
{
    fresh();
    unsigned room = QUEUE_SLOTS - QUEUE_STATES - 1;
    for (uint32_t i = 0; i < room; i++)
        CHECK(edge(i, 8) == QUEUE_OK);
    for (uint32_t i = 0; i < 100; i++)
        CHECK(edge(i, 8) == QUEUE_DROPPED);
    // State still has its room.
    for (unsigned k = 0; k < QUEUE_STATES; k++)
        CHECK(state(k, k) == QUEUE_OK);
    for (uint32_t i = 0; i < room; i++)
        CHECK(next(QUEUE_EDGE, 0, i));
    CHECK(next(QUEUE_LOST, 0, 0));
    for (unsigned k = 0; k < QUEUE_STATES; k++)
        CHECK(next(QUEUE_STATE, k, k));
    CHECK(!queue_next(&c, &e) && !c.ring.broken);
    CHECK(edge(5, 8) == QUEUE_OK && next(QUEUE_EDGE, 0, 5));
}

static void test_long(void)
{
    fresh();
    for (unsigned round = 0; round < 5; round++) {
        for (uint32_t i = 0; i < QUEUE_BLOBS; i++)
            CHECK(edge(i, QUEUE_EVENT_MAX) == QUEUE_OK);
        CHECK(edge(99, 200) == QUEUE_DROPPED);
        for (uint32_t i = 0; i < QUEUE_BLOBS; i++)
            CHECK(next(QUEUE_EDGE, 0, i) && e.size == QUEUE_EVENT_MAX);
        CHECK(next(QUEUE_LOST, 0, 0) && !queue_next(&c, &e));
    }
}

static void test_backlog(void)
{
    static struct queue_backlog b;
    b = (struct queue_backlog){};
    uint32_t n;
    for (n = 0; n < 100; n++)
        queue_backlog_post_edge(&b, &n, 4, 0);
    for (n = 0; n < 2 * QUEUE_STATES; n++)
        CHECK(queue_backlog_post_state(&b, n % QUEUE_STATES, &n, 4, 0) == QUEUE_OK);
    CHECK(b.count == QUEUE_BACKLOG);
    fresh();
    bool ring;
    queue_backlog_flush(&b, &p, &ring);
    CHECK(!b.count);
    for (uint32_t i = 0; i < QUEUE_SLOTS - QUEUE_STATES - 1; i++)
        CHECK(next(QUEUE_EDGE, 0, i));
    CHECK(next(QUEUE_LOST, 0, 0));
    for (unsigned k = 0; k < QUEUE_STATES; k++)
        CHECK(next(QUEUE_STATE, k, QUEUE_STATES + k));
    CHECK(!queue_next(&c, &e));
}

static void test_waiting(void)
{
    fresh();
    bool ring = true;
    CHECK(edge(0, 4) == QUEUE_OK && !queue_wait_begin(&c));
    CHECK(queue_next(&c, &e) && queue_wait_begin(&c));
    uint32_t v = 1;
    CHECK(queue_post_edge(&p, &v, 4, 0, &ring) == QUEUE_OK && ring);
    queue_wait_end(&c);
    CHECK(queue_post_edge(&p, &v, 4, 0, &ring) == QUEUE_OK && !ring);
}

int main(void)
{
    test_order_and_latest();
    test_lost();
    test_long();
    test_backlog();
    test_waiting();
    return TEST_RESULT();
}
