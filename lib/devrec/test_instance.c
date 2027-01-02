// SPDX-License-Identifier: BSD-2-Clause
// The lifecycle over a model device (drivers §5): a crash, a hang, a device that
// will not stop, DMA after death.
#include <devrec/instance.h>
#include <rt/string.h>
#include <rt/test.h>

static struct model {
    // What exists, and what the device could still do with it.
    bool lease, windows, stream, mastering, driver, confined_unit;
    enum pci_stopped answer;
    int fail_at; // the step that fails: 1..5
    int streams_made, streams_ended;
    char order[64];
    unsigned n;
    bool quiesced; // its driver reset the device, and said so
} m;

static void note(char c)
{
    if (m.n + 1 < sizeof m.order)
        m.order[m.n++] = c;
}

static enum vx_status step(int which, char c)
{
    note(c);
    return m.fail_at == which ? VX_NO_MEMORY : VX_OK;
}

static enum vx_status do_lease(void *)
{
    enum vx_status s = step(1, 'l');
    m.lease = s == VX_OK;
    return s;
}

static enum vx_status do_windows(void *)
{
    enum vx_status s = step(2, 'w');
    m.windows = s == VX_OK;
    return s;
}

static enum vx_status do_stream(void *, bool *confined)
{
    enum vx_status s = step(3, 's');
    if (s == VX_OK) {
        CHECK(!m.stream); // one stream a requester
        m.stream = true;
        m.streams_made++;
        *confined = m.confined_unit;
    }
    return s;
}

static enum vx_status do_vectors(void *)
{
    return step(4, 'v');
}

static enum vx_status do_launch(void *)
{
    enum vx_status s = step(5, 'g');
    if (s == VX_OK)
        m.driver = m.mastering = true;
    return s;
}

static void do_sever(void *)
{
    note('x');
    m.lease = m.windows = m.driver = false;
}

static enum pci_stopped do_stop(void *)
{
    note('p');
    CHECK(!m.driver && !m.windows); // no driver reaches the device now
    if (m.answer != PCI_STOPPED_UNSURE)
        m.mastering = false;
    return m.answer;
}

static void do_stream_end(void *)
{
    note('e');
    CHECK(m.stream);
    // I3: nothing is freed that the device could still write.
    CHECK(m.confined_unit || m.answer == PCI_STOPPED_RESET ||
          (m.quiesced && m.answer == PCI_STOPPED_QUIET));
    m.stream = false;
    m.streams_ended++;
}

static const struct devrec_effects effects = {do_lease,   do_windows,    do_stream,
                                              do_vectors, do_launch,     do_sever,
                                              do_stop,    do_stream_end, nullptr};

static struct devrec_instance fresh(bool confined, enum pci_stopped answer)
{
    memset(&m, 0, sizeof m);
    m.confined_unit = confined;
    m.answer = answer;
    return (struct devrec_instance){.effects = &effects};
}

static bool order(const char *want)
{
    bool same = !strcmp(m.order, want);
    memset(m.order, 0, sizeof m.order);
    m.n = 0;
    return same;
}

static void test_restart(void)
{
    struct devrec_instance i = fresh(false, PCI_STOPPED_RESET);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    CHECK(devrec_start(&i) == VX_BUSY && order(""));
    devrec_end(&i); // a crash
    CHECK(order("xpe") && !i.frozen && !m.lease);
    devrec_end(&i);
    CHECK(order(""));
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg") && m.streams_made == 2);
}

static void test_will_not_stop(void)
{
    // Unconfined and only quiet: kept, and no second instance.
    struct devrec_instance i = fresh(false, PCI_STOPPED_QUIET);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    devrec_end(&i);
    CHECK(order("xp") && i.frozen && m.stream);
    CHECK(devrec_start(&i) == VX_BUSY && order("p") && m.stream);
    m.answer = PCI_STOPPED_UNSURE;
    CHECK(devrec_start(&i) == VX_BUSY && order("p"));
    // A later reset that answers thaws it.
    m.answer = PCI_STOPPED_RESET;
    CHECK(devrec_start(&i) == VX_OK && order("pelwsvg") && !i.frozen);

    // Behind a unit the mapping goes, whatever the device does.
    i = fresh(true, PCI_STOPPED_UNSURE);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    devrec_end(&i);
    CHECK(order("xpe") && !i.frozen && !m.stream);
}

// At an ordered shutdown the driver says its device is reset: with that, quiet
// is enough to let go; unsure is not.
static void test_quiesced(void)
{
    struct devrec_instance i = fresh(false, PCI_STOPPED_QUIET);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    i.quiesced = m.quiesced = true;
    devrec_end(&i);
    CHECK(!i.stream && !i.frozen);
    i = fresh(false, PCI_STOPPED_UNSURE);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    i.quiesced = m.quiesced = true;
    devrec_end(&i);
    CHECK(i.stream && i.frozen);
}

static void test_failures(void)
{
    static const char *const want[] = {"lxp", "lwxp", "lwsxp", "lwsvxpe", "lwsvgxpe"};
    for (int at = 1; at <= 5; at++) {
        struct devrec_instance i = fresh(false, PCI_STOPPED_RESET);
        m.fail_at = at;
        CHECK(devrec_start(&i) == VX_NO_MEMORY);
        CHECK(order(want[at - 1]) && !i.made && !m.stream && !m.driver);
    }
}

// Unplug (§4.4): the gone device is not touched; with no unit in front its
// pages are kept until the bus says it cannot master; no instance follows.
static void test_unplug(void)
{
    struct devrec_instance i = fresh(false, PCI_STOPPED_RESET);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    devrec_remove(&i, false);
    CHECK(order("")); // the driver is ended first
    devrec_end(&i);
    CHECK(order("x") && i.frozen && m.stream);
    CHECK(devrec_start(&i) == VX_REVOKED && order(""));
    devrec_remove(&i, true);
    CHECK(order("e") && !i.frozen && !m.stream);

    i = fresh(true, PCI_STOPPED_RESET);
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
    devrec_remove(&i, false);
    devrec_end(&i);
    CHECK(order("xe") && !m.stream);
    CHECK(devrec_start(&i) == VX_REVOKED && order(""));
}

static void test_stop_first(void)
{
    struct devrec_instance i = fresh(true, PCI_STOPPED_RESET);
    i.stop_first = true;
    // Once, before the lease and the vectors.
    CHECK(devrec_start(&i) == VX_OK && order("plwsvg"));
    devrec_end(&i);
    CHECK(order("xpe"));
    CHECK(devrec_start(&i) == VX_OK && order("lwsvg"));
}

int main(void)
{
    test_stop_first();
    test_unplug();
    test_quiesced();
    test_restart();
    test_will_not_stop();
    test_failures();
    return TEST_RESULT();
}
