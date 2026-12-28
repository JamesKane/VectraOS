// SPDX-License-Identifier: BSD-2-Clause
// The ring's ordering, explored (kernel §3.11): no wake is lost, and an
// overwrite reader never keeps a torn record. The mutations show that the
// checker can fail.
#define VX_MODEL
#include "ring.c"

#include <check/model.inc>
#include <rt/test.h>

static alignas(8) uint8_t memory[384 + 64];
static struct ring producer, consumer;
static struct ring_reader reader;
static bool woken, slept;
static bool skip_fence; // mutation

static const struct ring_shape shape = {.slot_size = 8, .slot_count = 2};
static const struct ring_shape over = {.flags = RING_OVERWRITE, .slot_size = 24, .slot_count = 1};

static void setup_slots(void)
{
    memset(memory, 0, sizeof memory);
    ring_create(memory, &shape);
    ring_attach(&producer, memory, sizeof memory, &shape, RING_PRODUCER);
    ring_attach(&consumer, memory, sizeof memory, &shape, RING_CONSUMER);
    woken = slept = false;
}

static void produce_one(void)
{
    ring_produce(&producer);
    bool wake;
    if (skip_fence) {
        // The publish of advance() without its fence.
        producer.mine++;
        mc_store(cursor(&producer, PRODUCER_AT), producer.mine, memory_order_release);
        wake = mc_load(waiting(&producer, CONSUMER_AT), memory_order_relaxed) != 0;
    } else {
        ring_publish(&producer, &wake);
    }
    if (wake)
        woken = true;
}

static void consume_or_sleep(void)
{
    if (!ring_consume(&consumer))
        slept = ring_wait_begin(&consumer);
}

// Asleep with something in the ring and nobody to wake it: lost.
static void check_wake(void)
{
    MC_ASSERT(!slept || woken);
}

static void setup_over(void)
{
    memset(memory, 0, sizeof memory);
    ring_create(memory, &over);
    ring_attach(&producer, memory, sizeof memory, &over, RING_PRODUCER);
    uint64_t first[2] = {1, 1};
    ring_write(&producer, first, sizeof first);
    ring_reader_attach(&reader, memory, sizeof memory, &over);
}

static void overwrite(void)
{
    uint64_t second[2] = {2, 2};
    ring_write(&producer, second, sizeof second);
}

static void read_whole(void)
{
    uint64_t got[2];
    if (ring_read(&reader, got))
        MC_ASSERT(got[0] == got[1]);
}

int main(void)
{
    struct mc_model wake = {
        .name = "ring wake",
        .setup = setup_slots,
        .thread = {produce_one, consume_or_sleep},
        .done = check_wake,
        .store_buffers = true,
    };
    struct mc_result r = mc_run(&wake);
    CHECK(!r.failed && r.executions > 10);

    skip_fence = true;
    r = mc_run(&wake);
    CHECK(r.failed); // the mutation must be caught

    struct mc_model torn = {
        .name = "ring overwrite",
        .setup = setup_over,
        .thread = {overwrite, read_whole},
        .preemptions = 4,
    };
    r = mc_run(&torn);
    CHECK(!r.failed && r.executions > 10);
    return TEST_RESULT();
}
