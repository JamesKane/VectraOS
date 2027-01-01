// SPDX-License-Identifier: BSD-2-Clause
// The network driver as it ships, with the framework (drivers §5).
#define vx_main net_main
#include "../../../drivers/virtio-net/net.c"
#include "world.h"

static const struct driver driver = {.name = "virtio-net",
                                     .probe = probe,
                                     .status = status,
                                     .interrupted = interrupted,
                                     .quiesce = quiesce,
                                     .deadline = deadline,
                                     .expired = expired,
                                     .port = &net.port,
                                     .host = &host};

static uint8_t *buffer;

static void start_instance(void)
{
    instance();
    memset(&net, 0, sizeof net);
    serve(&driver);
    unsigned n;
    CHECK(port_buffer(&client, 1, &n, &buffer) == 0 && n == 0);
}

static void fresh(void)
{
    device(1);
    start_instance();
}

static void works(void)
{
    struct queue_cqe done = {};
    memset(buffer, 0x33, 60);
    CHECK(port_submit(&client, NET_OP_TRANSMIT, 0, 0, 0, 60, 1) && finished(&done));
    CHECK(!done.status && dev.sent_length == 60 && dev.sent[59] == 0x33);
    CHECK(port_submit(&client, NET_OP_RECEIVE, 0, 0, 2048, NET_FRAME_MAX, 2) && !finished(&done));
    uint8_t frame[64];
    memset(frame, 0x44, sizeof frame);
    CHECK(arrives(frame, sizeof frame));
    CHECK(finished(&done) && done.tag == 2 && done.count == sizeof frame && buffer[2048] == 0x44);
}

static void test_serves(void)
{
    fresh();
    CHECK(said("vx-check: driver.confined pass") && said("virtio-net: link up, confined"));
    works();
    // A frame nobody waits for is dropped, and the buffer given back.
    uint8_t frame[64] = {};
    for (unsigned i = 0; i < 3 * RECEIVES; i++) {
        CHECK(arrives(frame, sizeof frame));
        run();
    }
    works();
}

// It reports no link changes: net takes the refusal to say so (drvclass/net.h).
static void test_no_link_reports(void)
{
    fresh();
    struct queue_cqe done = {};
    CHECK(port_submit(&client, NET_OP_LINK, 1, 0, 0, 0, 4) && finished(&done));
    CHECK(done.status == PORT_ERROR_UNSUPPORTED);
    works();
}

static void test_no_answer_and_fault(void)
{
    fresh();
    struct queue_cqe done = {};
    unsigned resets = dev.resets;
    dev.silent = true;
    CHECK(port_submit(&client, NET_OP_TRANSMIT, 0, 0, 0, 60, 3) && !finished(&done));
    dev.silent = false;
    pass(NET_SEND_NS + SECOND);
    CHECK(finished(&done) && done.status == PORT_ERROR_TIMED_OUT && dev.resets > resets);
    works();
    // The device writes where it may not: the driver takes it back.
    resets = dev.resets;
    CHECK(!reach(UINT64_C(1) << 40, 1, 2));
    run();
    CHECK(dev.resets > resets && said("virtio-net: reset"));
    works();
}

static void test_dies_stops_and_is_unplugged(void)
{
    fresh();
    start_instance(); // the last one left its receive buffers with the device
    CHECK(!dev.taken_while_running);
    works();
    ask(DRV_QUIESCE);
    CHECK(ready_bits() == DRV_STOPPED && !dev.status);
    fresh();
    dev.gone = true;
    w.may_end = true;
    if (!setjmp(w.ended)) {
        CHECK(vx_signal_raise(w.line, 1) == VX_OK);
        run();
        CHECK(!"it went on with a device that is not there");
    }
    CHECK(w.code == 1);
}

int main(void)
{
    test_serves();
    test_no_link_reports();
    test_no_answer_and_fault();
    test_dies_stops_and_is_unplugged();
    return TEST_RESULT();
}
