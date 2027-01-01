// SPDX-License-Identifier: BSD-2-Clause
// The RTL8126 driver as it ships, with the framework, over a model of the
// chip's registers (drivers §5; M6-3).
#include "rge_driver.h"

static uint8_t *buffer; // a page for what is sent, a page for what is received
#define RECEIVE_AT 4096u

static void start_instance(void)
{
    instance();
    memset(&rge, 0, sizeof rge);
    serve(&driver);
    unsigned n;
    CHECK(port_buffer(&client, 2, &n, &buffer) == 0 && n == 0);
}

// A new chip, its driver, and the link up.
static void fresh(void)
{
    power_on();
    start_instance();
    model_negotiated();
    run();
}

static bool sends(uint8_t byte, uint32_t length, struct queue_cqe *done)
{
    memset(buffer, byte, length);
    return port_submit(&client, NET_OP_TRANSMIT, 0, 0, 0, length, 1) && finished(done);
}

static void works(void)
{
    struct queue_cqe done = {};
    CHECK(sends(0x33, 60, &done) && !done.status && done.count == 60);
    CHECK(model.sent_length == 60 && model.sent[0] == 0x33 && model.sent[59] == 0x33);
    CHECK(port_submit(&client, NET_OP_RECEIVE, 0, 0, RECEIVE_AT, NET_FRAME_MAX, 2));
    CHECK(!finished(&done));
    uint8_t frame[64];
    memset(frame, 0x44, sizeof frame);
    CHECK(arrives(frame, sizeof frame));
    CHECK(finished(&done) && done.tag == 2 && !done.status && done.count == sizeof frame &&
          buffer[RECEIVE_AT] == 0x44);
}

static void test_bring_up(void)
{
    power_on();
    // As firmware may leave it: running, over rings that are not ours.
    reg_set(RGE_CMD, 1, RGE_CMD_TXENB | RGE_CMD_RXENB);
    reg_set(RGE_RXDESC_LO, 4, 0xdead000);
    start_instance();
    CHECK(said("vx-check: driver.confined pass"));
    CHECK(!model.violations && !model.ungated_resets && !w.faults);
    // Reset before anything of ours is given to it; the MAC's code while it is
    // stopped, the PHY's after the PHY's reset; the gate opened before receive
    // and transmit, and the mask last.
    CHECK(model.first_reset && model.first_reset < model.ring_address_at);
    CHECK(model.mac_code_at && model.mac_code_at < model.last_reset);
    CHECK(model.last_reset < model.ring_address_at);
    CHECK(model.phy_reset_at < model.phy_code_at && model.phy_code_at < model.enabled_at);
    CHECK(model.ring_address_at < model.gate_opened_at && model.gate_opened_at < model.enabled_at);
    CHECK(model.enabled_at < model.unmasked_at);
    CHECK(reg_get(RGE_CMD, 1) == (RGE_CMD_TXENB | RGE_CMD_RXENB));
    CHECK(reg_get(RGE_IMR, 4) == RGE_INTRS && reg_get(RGE_RXMAXSIZE, 2) == RGE_RX_BYTES);
    CHECK(reg_get(RGE_MAC0, 4) == MODEL_MAC_LOW && reg_get(RGE_MAC4, 2) == MODEL_MAC_HIGH);
    // 10, 100 and 1000 advertised, not 2.5 or 5 Gb/s.
    CHECK(phy_get(0xa408) == 0x0de0 && phy_get(0xa412) == 0x0300);
    CHECK(!(phy_get(0xa5d4) & 0x0180));
    CHECK(said("rge: mac 00:44:11:22:55:66, code MAC loaded PHY loaded, link down, confined"));
    uint64_t a = 0, b = 0, c = 1;
    CHECK(port_info(&client, &a, &b, &c) == 0 && a == 0x665522114400u && b == NET_FRAME_MAX && !c);
    model_negotiated();
    run();
    CHECK(said("rge: link up, 1000 Mb/s"));
    CHECK(port_info(&client, &a, &b, &c) == 0 && c);
    works();
}

static void test_code(void)
{
    fresh();
    CHECK(model.mac_code_writes == rge_mac_code_count);
    CHECK(model.phy_code_writes == rge_phy_code_count);
    CHECK(model.ext[0x801e] == RGE_PHY_CODE_VERSION);
    // The chip holds both now: not loaded again.
    forget();
    start_instance();
    CHECK(!model.mac_code_writes && !model.phy_code_writes);
    CHECK(said("rge: mac 00:44:11:22:55:66, code MAC held PHY held"));
    // One of them lost: that one alone.
    model.ext[0x801e] = 0;
    forget();
    start_instance();
    CHECK(!model.mac_code_writes && model.phy_code_writes && model.renegotiations);
    model.mcu[2][(0xf9fe - 0xf800) / 2] ^= 1;
    forget();
    model_negotiated();
    start_instance();
    CHECK(model.mac_code_writes == rge_mac_code_count && !model.phy_code_writes);
}

static void test_link_kept(void)
{
    fresh();
    forget();
    start_instance(); // the last one's PHY is linked, as it left it
    CHECK(!model.renegotiations && said("rge: mac 00:44:11:22:55:66, code MAC held PHY held, "
                                        "link up, kept"));
    works();
    // A quiesce, as before a warm boot, leaves the PHY alone.
    ask(DRV_QUIESCE);
    CHECK(ready_bits() == DRV_STOPPED && model_link() && !model.renegotiations);
    // Linked as another left it, advertising 2.5 Gb/s too: done over.
    model.phy_space[0xa5d4 / 2] |= 0x0080;
    start_instance();
    CHECK(model.renegotiations && !model_link() && !said("kept"));
    CHECK(!(phy_get(0xa5d4) & 0x0180));
}

static void test_rings(void)
{
    fresh();
    struct queue_cqe done = {};
    // Round both rings, more than once.
    for (unsigned i = 0; i < 3 * TX_RING; i++) {
        CHECK(sends((uint8_t)i, 60 + i % 100, &done) && !done.status);
        CHECK(model.sent_length == 60 + i % 100 && model.sent[0] == (uint8_t)i);
    }
    CHECK(model.frames_sent == 3 * TX_RING);
    uint8_t frame[64] = {};
    for (unsigned i = 0; i < 3 * RX_RING; i++) {
        CHECK(arrives(frame, sizeof frame)); // nobody waits: dropped, given back
        run();
    }
    works();
    // A frame whose bytes are in two pieces of memory takes two descriptors.
    w.paged = true;
    unsigned n;
    uint8_t *two;
    CHECK(port_buffer(&client, 2, &n, &two) == 0);
    w.paged = false;
    unsigned before = model.descriptors_sent;
    for (unsigned i = 0; i < TX_RING; i++) {
        memset(two + 4096 - 700, 1, 700);
        memset(two + 4096, 2, 800);
        CHECK(port_submit(&client, NET_OP_TRANSMIT, 0, n, 4096 - 700, 1500, 9) && finished(&done));
        CHECK(!done.status && model.sent_length == 1500 && model.sent[699] == 1 &&
              model.sent[700] == 2);
    }
    CHECK(model.descriptors_sent == before + 2 * TX_RING);
}

static void test_ownership(void)
{
    fresh();
    struct queue_cqe done = {};
    // While the chip has a frame, its buffer is the chip's: a client that goes
    // does not get it detached (world_core.h checks each detach).
    model.silent = true;
    CHECK(!sends(5, 100, &done));
    port_close(&client);
    run();
    CHECK(rge.tx_busy == 1);
    model.silent = false;
    // It is never taken: overdue, the chip is stopped, then the buffer goes.
    unsigned resets = model.resets;
    pass(NET_SEND_NS + SECOND);
    CHECK(model.resets > resets && !rge.tx_busy && !model.ungated_resets && !w.faults);
    CHECK(said("rge: reset"));
}

static void test_hostile_completions(void)
{
    fresh();
    struct queue_cqe done = {};
    CHECK(port_submit(&client, NET_OP_RECEIVE, 0, 0, RECEIVE_AT, NET_FRAME_MAX, 7));
    CHECK(!finished(&done));
    memset(buffer + RECEIVE_AT, 0, 4096);
    static const uint32_t bad[] = {
        RGE_DESC_RXSOF | RGE_DESC_RXEOF,                        // no length
        RGE_DESC_RXSOF | RGE_DESC_RXEOF | 3,                    // less than the FCS
        RGE_DESC_RXSOF | RGE_DESC_RXEOF | 17,                   // no header
        RGE_DESC_RXSOF | RGE_DESC_RXEOF | (NET_FRAME_MAX + 5),  // too long
        RGE_DESC_RXSOF | RGE_DESC_RXEOF | 0x3fff,               // past the buffer
        RGE_DESC_RXSOF | RGE_DESC_RXEOF | RGE_DESC_RXERR | 100, // in error
        RGE_DESC_RXSOF | 100,                                   // not all of it
        RGE_DESC_RXEOF | 100,
        0xffffffff,
    };
    uint64_t errors = rge.errors;
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++)
        CHECK(hands_back(bad[i]) && !finished(&done));
    CHECK(rge.errors == errors + sizeof bad / sizeof *bad);
    // Every descriptor at once, over and over.
    for (unsigned turn = 0; turn < 2; turn++) {
        for (unsigned i = 0; i < RX_RING; i++)
            CHECK(hands_back(0xffffffff));
        CHECK(!hands_back(0xffffffff)); // all given back, none yet looked at
        run();
    }
    uint8_t frame[64];
    memset(frame, 0x66, sizeof frame);
    CHECK(arrives(frame, sizeof frame) && finished(&done) && done.count == sizeof frame);
    // A frame the chip says it failed.
    model.silent = true;
    CHECK(!sends(1, 60, &done));
    struct rge_desc *d = ring_desc(RGE_TXDESC_LO, model.tx_at, 3);
    CHECK(d && d->word[0] & RGE_DESC_OWN);
    if (d)
        d->word[0] = (d->word[0] & ~RGE_DESC_OWN) | RGE_DESC_TXERR;
    model.tx_at++;
    model.silent = false;
    raise_cause(RGE_ISR_TX_ERR);
    CHECK(finished(&done) && done.status == PORT_ERROR_IO);
    // Causes with nothing behind them, and all of them.
    raise_cause(RGE_ISR_TX_OK | RGE_ISR_RX_OK | RGE_ISR_PCS_TIMEOUT);
    run();
    works();
}

static void test_resets(void)
{
    fresh();
    struct queue_cqe done = {};
    forget();
    unsigned resets = model.resets;
    // Not sent in time.
    model.silent = true;
    CHECK(!sends(1, 60, &done));
    model.silent = false;
    pass(NET_SEND_NS + SECOND);
    CHECK(finished(&done) && done.status == PORT_ERROR_TIMED_OUT && model.resets > resets);
    // The link was kept through it: nothing autonegotiated again.
    CHECK(!model.violations && !model.ungated_resets && !model.renegotiations);
    works();
    // The chip reaches where it may not.
    resets = model.resets;
    CHECK(!reach(UINT64_C(1) << 40, 1, 2));
    run();
    CHECK(model.resets > resets && said("rge: reset"));
    model_negotiated();
    works();
    // And says that the system failed it: the third in a minute is one too many.
    resets = model.resets;
    w.may_end = true;
    if (!setjmp(w.ended)) {
        raise_cause(RGE_ISR_SYSTEM_ERR);
        run();
        CHECK(!"a third reset in a minute was survived");
    }
    CHECK(w.code == 1);
}

static void test_system_error(void)
{
    fresh();
    unsigned resets = model.resets;
    raise_cause(RGE_ISR_SYSTEM_ERR);
    run();
    CHECK(model.resets > resets && said("rge: reset"));
    works();
}

static void test_reset_that_does_not_end(void)
{
    fresh();
    struct queue_cqe done = {};
    model.silent = true;
    CHECK(!sends(1, 60, &done));
    model.stuck = true;
    w.may_end = true;
    // The chip keeps the buffer: nothing of it is handed back.
    if (!setjmp(w.ended)) {
        pass(NET_SEND_NS + SECOND);
        CHECK(!"it went on with a chip that does not reset");
    }
    CHECK(w.code == 1 && rge.tx_busy == 1);
}

static void test_quiesce_and_restart(void)
{
    fresh();
    struct queue_cqe done = {};
    model.silent = true;
    CHECK(!sends(2, 60, &done));
    ask(DRV_QUIESCE);
    // Stopped: nothing of it is with the chip, whatever the rings still say.
    CHECK(ready_bits() == DRV_STOPPED);
    CHECK(!(reg_get(RGE_CMD, 1) & (RGE_CMD_TXENB | RGE_CMD_RXENB)));
    CHECK(reg_get(RGE_PPSW, 1) & RGE_PPSW_RXDV_GATE && !reg_get(RGE_IMR, 4));
    uint8_t frame[64] = {};
    CHECK(!arrives(frame, sizeof frame) && !w.faults);
    // An instance that dies with the chip running: its memory goes with its
    // stream, and the next stops the chip before it gives it anything.
    model.silent = false;
    start_instance();
    CHECK(running(RGE_CMD_RXENB));
    forget();
    start_instance();
    CHECK(!model.violations && !model.ungated_resets && !w.faults);
    CHECK(model.first_reset && model.first_reset < model.ring_address_at);
    works();
}

// The instance goes on running after it has said it is quiet.
static void test_quiet_stays(void)
{
    fresh();
    struct queue_cqe done = {};
    model.silent = true;
    CHECK(!sends(1, 60, &done));
    ask(DRV_QUIESCE);
    unsigned resets = model.resets;
    CHECK(port_submit(&client, NET_OP_TRANSMIT, 0, 0, 0, 60, 70));
    for (unsigned i = 0; i < 4; i++)
        pass(NET_SEND_NS + SECOND);
    CHECK(model.resets == resets && !reg_get(RGE_IMR, 4));
    CHECK(!(reg_get(RGE_CMD, 1) & (RGE_CMD_TXENB | RGE_CMD_RXENB)));

    // With the link down and watched, no poll opens the mask again.
    power_on();
    start_instance();
    CHECK(port_submit(&client, NET_OP_LINK, 0, 0, 0, 0, 71) && !finished(&done));
    ask(DRV_QUIESCE);
    for (unsigned i = 0; i < 3; i++)
        pass(2 * SECOND);
    CHECK(!reg_get(RGE_IMR, 4));
}

static void test_link_reports(void)
{
    power_on();
    start_instance();
    struct queue_cqe done = {};
    // Told it is down, which it is: held. Up: completed.
    CHECK(port_submit(&client, NET_OP_LINK, 0, 0, 0, 0, 50) && !finished(&done));
    model_negotiated();
    CHECK(finished(&done) && done.tag == 50 && !done.status && done.count == 1);
    // One out of date is answered at once.
    CHECK(port_submit(&client, NET_OP_LINK, 0, 0, 0, 0, 51) && finished(&done));
    CHECK(done.count == 1);
    CHECK(port_submit(&client, NET_OP_LINK, 1, 0, 0, 0, 52) && !finished(&done));
    CHECK(port_submit(&client, NET_OP_LINK, 1, 0, 0, 0, 53) && finished(&done));
    CHECK(done.tag == 53 && done.status == PORT_ERROR_INVALID);
    model_unplugged_wire();
    CHECK(finished(&done) && done.tag == 52 && done.count == 0);
    // With the link down nothing is given to the chip, and a send still ends.
    unsigned before = model.descriptors_sent;
    CHECK(sends(1, 60, &done) && !done.status && model.descriptors_sent == before);
    // The interrupt that would say it is up is lost: it is looked for.
    CHECK(port_submit(&client, NET_OP_LINK, 0, 0, 0, 0, 54) && !finished(&done));
    model.wire = model.up = true;
    CHECK(!finished(&done));
    pass(LINK_POLL_NS);
    CHECK(finished(&done) && done.tag == 54 && done.count == 1);
    // A client that goes with a request out.
    CHECK(port_submit(&client, NET_OP_LINK, 1, 0, 0, 0, 55) && !finished(&done));
    port_close(&client);
    run();
    CHECK(!rge.watch[0]);
}

static void test_link_lost_while_sending(void)
{
    fresh();
    struct queue_cqe done = {};
    model.silent = true;
    CHECK(!sends(3, 60, &done));
    model_unplugged_wire();
    run();
    // No wire is no fault of the chip's: no reset.
    unsigned resets = model.resets;
    for (unsigned i = 0; i < 5; i++)
        pass(NET_SEND_NS + SECOND);
    CHECK(model.resets == resets && !finished(&done));
    model.silent = false;
    model_negotiated();
    model_transmit();
    CHECK(finished(&done) && !done.status);
}

static void test_not_ours(void)
{
    power_on();
    model.hwrev = 0x64900000; // the RTL8126_1
    instance();
    memset(&rge, 0, sizeof rge);
    w.may_end = true;
    if (!setjmp(w.ended)) {
        (void)drv_begin(&driver);
        CHECK(!"it drove a chip it does not know");
    }
    CHECK(w.code == DRV_EXIT_CANNOT && !model.resets);
}

static void test_unplugged(void)
{
    fresh();
    model.gone = true;
    w.may_end = true;
    if (!setjmp(w.ended)) {
        CHECK(vx_signal_raise(w.line, 1) == VX_OK);
        run();
        CHECK(!"it went on with a chip that is not there");
    }
    CHECK(w.code == 1);
}

int main(void)
{
    test_bring_up();
    test_code();
    test_link_kept();
    test_rings();
    test_ownership();
    test_hostile_completions();
    test_resets();
    test_system_error();
    test_reset_that_does_not_end();
    test_quiesce_and_restart();
    test_quiet_stays();
    test_link_reports();
    test_link_lost_while_sending();
    test_not_ours();
    test_unplugged();
    return TEST_RESULT();
}
