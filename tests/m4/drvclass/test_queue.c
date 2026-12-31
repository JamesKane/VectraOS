// SPDX-License-Identifier: BSD-2-Clause
// The lifecycle of requests over a model device (drivers §5): a full queue, a
// device that never answers, one that faults, one that will not stop, one that
// does not come back, a client that goes, and the cap on resets.
#include <drvclass/block.h>
#include <drvclass/queue.h>
#include <rt/string.h>
#include <rt/test.h>

#define SECOND UINT64_C(1000000000)

static struct {
    uint64_t now;
    unsigned room, stops, starts;
    bool stoppable, startable;
    // What the device holds: it may write these buffers.
    struct port_io *at[DRVQ_SLOTS];
    struct {
        struct port_io *io;
        int32_t status;
        bool while_held;
    } done[64];
    unsigned dones;
} m;

static bool model_submit(void *ctx, unsigned n, struct port_io *io)
{
    (void)ctx;
    unsigned held = 0;
    for (unsigned i = 0; i < DRVQ_SLOTS; i++)
        held += m.at[i] != nullptr;
    if (held >= m.room)
        return false;
    m.at[n] = io;
    return true;
}

static void model_complete(void *ctx, struct port_io *io, int32_t status, uint32_t count)
{
    (void)ctx;
    (void)count;
    bool held = false;
    for (unsigned i = 0; i < DRVQ_SLOTS; i++)
        held |= m.at[i] == io;
    m.done[m.dones].io = io;
    m.done[m.dones].status = status;
    m.done[m.dones++].while_held = held;
}

static bool model_stop(void *ctx)
{
    (void)ctx;
    m.stops++;
    if (m.stoppable)
        memset(m.at, 0, sizeof m.at);
    return m.stoppable;
}

static bool model_start(void *ctx)
{
    (void)ctx;
    m.starts++;
    return m.startable;
}

static uint64_t model_now(void *ctx)
{
    (void)ctx;
    return m.now;
}

static const struct drvq_ops ops = {model_submit, model_complete, model_stop,
                                    model_start,  model_now,      nullptr};
static struct drvq q;
static struct port_io io[8];

static void fresh(unsigned room)
{
    memset(&m, 0, sizeof m);
    m.now = SECOND;
    m.room = room;
    m.stoppable = m.startable = true;
    for (unsigned i = 0; i < 8; i++)
        io[i] = (struct port_io){.length = 512, .client = i % 2};
    drvq_init(&q, &ops, DRVQ_SLOTS, BLOCK_ALLOW_NS, BLOCK_PER_MIB_NS);
}

static void finish(unsigned n)
{
    m.at[n] = nullptr;
    struct port_io *got = drvq_take(&q, n);
    CHECK(got);
    model_complete(nullptr, got, 0, got->length);
    drvq_feed(&q);
}

static void test_full_and_order(void)
{
    fresh(2);
    for (unsigned i = 0; i < 4; i++)
        drvq_give(&q, &io[i]);
    CHECK(m.at[0] == &io[0] && m.at[1] == &io[1] && q.waits == 2);
    finish(1);
    CHECK(m.at[1] == &io[2] && q.waits == 1);
    CHECK(!drvq_take(&q, DRVQ_SLOTS));
}

static void test_never_answers(void)
{
    fresh(2);
    for (unsigned i = 0; i < 3; i++)
        drvq_give(&q, &io[i]);
    bool reset;
    CHECK(drvq_deadline(&q) == SECOND + BLOCK_ALLOW_NS);
    m.now = drvq_deadline(&q) - 1;
    CHECK(drvq_expire(&q, &reset) && !reset && !m.dones);
    m.now++;
    CHECK(drvq_expire(&q, &reset) && reset && m.stops == 1 && m.starts == 1);
    // What it had timed out, only once it was stopped; what waited goes on.
    CHECK(m.dones == 2 && m.done[0].status == PORT_ERROR_TIMED_OUT);
    CHECK(!m.done[0].while_held && !m.done[1].while_held && m.at[0] == &io[2] && !q.waits);
}

static void test_cap(void)
{
    fresh(1);
    drvq_give(&q, &io[0]);
    CHECK(drvq_reset(&q, PORT_ERROR_IO));
    CHECK(drvq_reset(&q, PORT_ERROR_IO));
    drvq_give(&q, &io[1]);
    CHECK(!drvq_reset(&q, PORT_ERROR_IO) && m.stops == 2 && m.dones == 1);
    // Spread over more than a minute, they are not counted together.
    fresh(1);
    for (unsigned i = 0; i < 5; i++, m.now += 61 * SECOND)
        CHECK(drvq_reset(&q, PORT_ERROR_IO));
}

static void test_will_not_stop(void)
{
    fresh(2);
    drvq_give(&q, &io[0]);
    m.stoppable = false;
    // Nothing is handed back: the device may still write it.
    CHECK(!drvq_reset(&q, PORT_ERROR_IO) && !m.dones && !m.starts);
    fresh(2);
    drvq_give(&q, &io[0]);
    m.startable = false;
    CHECK(!drvq_reset(&q, PORT_ERROR_IO) && m.dones == 1 && !m.done[0].while_held);
}

static void test_client_gone(void)
{
    fresh(1);
    for (unsigned i = 0; i < 5; i++)
        drvq_give(&q, &io[i]);
    drvq_cancel(&q, 1);
    CHECK(m.dones == 2 && m.done[0].io == &io[1] && m.done[1].io == &io[3]);
    CHECK(m.done[0].status == PORT_ERROR_ABORTED && q.waits == 2);
    finish(0);
    CHECK(m.at[0] == &io[2]);
}

static void test_block_check(void)
{
    struct port_io r = {.op = BLOCK_OP_READ, .offset = 9, .length = 512};
    CHECK(!block_check(&r, 10, 512, 0));
    r.length = 1024;
    CHECK(block_check(&r, 10, 512, 0) == PORT_ERROR_INVALID);
    r = (struct port_io){.op = BLOCK_OP_WRITE, .offset = UINT64_MAX, .length = 512};
    CHECK(block_check(&r, 10, 512, 0) == PORT_ERROR_INVALID);
    r.offset = 0;
    CHECK(block_check(&r, 10, 512, BLOCK_F_READ_ONLY) == PORT_ERROR_UNSUPPORTED);
    r = (struct port_io){.op = BLOCK_OP_FLUSH, .length = 512};
    CHECK(block_check(&r, 10, 512, 0) == PORT_ERROR_INVALID);
    r.op = 9;
    CHECK(block_check(&r, 10, 512, 0) == PORT_ERROR_UNSUPPORTED);
}

int main(void)
{
    test_full_and_order();
    test_never_answers();
    test_cap();
    test_will_not_stop();
    test_client_gone();
    test_block_check();
    return TEST_RESULT();
}
