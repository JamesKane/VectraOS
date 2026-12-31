// SPDX-License-Identifier: BSD-2-Clause
// The block driver as it ships, with the framework (drivers §5): its probe,
// transfers, a device that does not answer, one that faults, a driver that dies
// with work at its device, a device unplugged, and the stop.
#define vx_main blk_main
#include "../../../drivers/virtio-blk/blk.c"
#include "world.h"

static const struct driver driver = {.name = "virtio-blk",
                                     .probe = probe,
                                     .status = status,
                                     .interrupted = interrupted,
                                     .quiesce = quiesce,
                                     .deadline = deadline,
                                     .expired = expired,
                                     .stall = stall,
                                     .stray = stray,
                                     .port = &blk.port,
                                     .host = &host};

static uint8_t *buffer;

static void start_instance(void)
{
    instance();
    memset(&blk, 0, sizeof blk);
    serve(&driver);
    unsigned n;
    CHECK(port_buffer(&client, 1, &n, &buffer) == 0 && n == 0);
}

static void fresh(void)
{
    device(2);
    memcpy(dev.disk, "VECTRA-DISK", 11);
    start_instance();
}

static int32_t transfer(uint32_t op, uint64_t sector)
{
    struct queue_cqe done = {};
    CHECK(port_submit(&client, op, sector, 0, 0, 512, 1) && finished(&done));
    return done.status;
}

static void works(void)
{
    memset(buffer, 0x5a, 512);
    CHECK(transfer(BLOCK_OP_WRITE, 9) == 0 && dev.disk[9 * 512 + 511] == 0x5a);
    memset(buffer, 0, 512);
    CHECK(transfer(BLOCK_OP_READ, 9) == 0 && buffer[0] == 0x5a);
}

static void test_serves(void)
{
    fresh();
    CHECK(said("vx-check: driver.confined pass") && said("virtio-blk: 2048 sectors, confined"));
    // The probe's provoked faults: both stopped, and the device taken back.
    CHECK(said("vx-check: iommu.outside pass") && said("vx-check: iommu.readonly pass") &&
          said("vx-check: iommu.recovered pass"));
    uint64_t sectors, size, flags;
    CHECK(port_info(&client, &sectors, &size, &flags) == 0 && sectors == DISK_SECTORS);
    works();
    CHECK(transfer(BLOCK_OP_FLUSH, 0) == PORT_ERROR_INVALID); // a flush has no length
    CHECK(transfer(BLOCK_OP_READ, DISK_SECTORS) == PORT_ERROR_INVALID);
    ask(DRV_PING);
    CHECK(ready_bits() == DRV_PONG);
}

static void test_no_answer(void)
{
    fresh();
    unsigned resets = dev.resets;
    dev.silent = true;
    struct queue_cqe done = {};
    CHECK(port_submit(&client, BLOCK_OP_READ, 0, 0, 0, 512, 2) && !finished(&done));
    pass(BLOCK_ALLOW_NS - SECOND);
    CHECK(!finished(&done) && dev.resets == resets);
    dev.silent = false; // it answers the next one
    pass(2 * SECOND);
    CHECK(finished(&done) && done.tag == 2 && done.status == PORT_ERROR_TIMED_OUT);
    CHECK(dev.resets > resets && said("virtio-blk: reset after no answer"));
    works();
}

static void test_fault(void)
{
    fresh();
    unsigned resets = dev.resets;
    ask(DRV_STRAY);
    struct queue_cqe done = {};
    CHECK(port_submit(&client, BLOCK_OP_READ, 0, 0, 0, 512, 3) && finished(&done));
    CHECK(done.status == PORT_ERROR_IO && dev.resets > resets &&
          said("virtio-blk: reset after a fault"));
    works();
    // A third within the minute: this instance is not the one to go on.
    for (unsigned i = 0; i < 2; i++) {
        ask(DRV_STRAY);
        w.may_end = i == 1;
        if (setjmp(w.ended))
            break;
        CHECK(port_submit(&client, BLOCK_OP_READ, 0, 0, 0, 512, 4) && finished(&done));
    }
    CHECK(w.code == 1);
}

static void test_dies_with_work(void)
{
    fresh();
    dev.silent = true;
    for (unsigned i = 0; i < 4; i++)
        CHECK(port_submit(&client, BLOCK_OP_WRITE, 20 + i, 0, 0, 512, i));
    run();
    // Ended where it stands, its device still running with its queues.
    CHECK(dev.status & 4 && dev.queue[0].enable);
    dev.silent = false;
    start_instance();
    // The next instance reset the device before it gave it anything.
    CHECK(!dev.taken_while_running);
    works();
}

static void test_unplugged(void)
{
    fresh();
    struct queue_cqe done = {};
    dev.silent = true;
    CHECK(port_submit(&client, BLOCK_OP_READ, 0, 0, 0, 512, 5) && !finished(&done));
    dev.gone = true;
    w.may_end = true;
    if (!setjmp(w.ended)) {
        pass(BLOCK_ALLOW_NS + SECOND);
        CHECK(!"it went on with a device that is not there");
    }
    // It could not be stopped, so nothing was handed back as done with.
    CHECK(w.code == 1 && !port_wait(&client, &done, 1));
}

static void test_stop(void)
{
    fresh();
    ask(DRV_QUIESCE);
    CHECK(ready_bits() == DRV_STOPPED && !dev.status);
    // One that will not stop is not said to be stopped.
    fresh();
    dev.gone = true;
    ask(DRV_QUIESCE);
    CHECK(!ready_bits());
}

int main(void)
{
    test_serves();
    test_no_answer();
    test_fault();
    test_dies_with_work();
    test_unplugged();
    test_stop();
    return TEST_RESULT();
}
