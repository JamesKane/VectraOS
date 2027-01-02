// SPDX-License-Identifier: BSD-2-Clause
// net's side of its cards (services/net/nic.c) over the shipping drivers: which
// interface a card is given, and what is said of its link.
#include "rge_driver.h"
#undef SENDS // the driver's; net has its own
#include "../../../services/net/nic.c"

struct net net;

static struct {
    unsigned added, links, inputs, unlinks;
    struct {
        unsigned index;
        bool up;
        uint8_t mac[INET_MAC];
    } link[16];
    unsigned input_index;
    const char *card; // the one name under /dev/net
    bool greets;      // a frame is sent on hearing the link is up, as DHCP does
} seen;

bool net_add_interface(unsigned index)
{
    seen.added |= 1u << index;
    return true;
}

void net_link(unsigned index, const uint8_t mac[INET_MAC], bool up)
{
    if (seen.links < 16) {
        seen.link[seen.links].index = index;
        seen.link[seen.links].up = up;
        memcpy(seen.link[seen.links].mac, mac, INET_MAC);
    }
    seen.links++;
    uint8_t frame[64] = {};
    if (up && seen.greets)
        nic_send(index, frame, sizeof frame);
}

void net_input(unsigned index, const uint8_t *frame, size_t length)
{
    (void)frame;
    (void)length;
    seen.input_index = index;
    seen.inputs++;
}

void net_unlink(unsigned index)
{
    (void)index;
    seen.unlinks++;
}

int32_t ns_list(struct ns *ns, const char *path, ns_entry_fn *entry, void *ctx)
{
    (void)ns;
    if (strcmp(path, "/dev/net"))
        return -1;
    entry(ctx, seen.card, NODE_KIND_FILE);
    return 0;
}

int32_t ns_read_file(struct ns *ns, const char *path, void *buffer, size_t size, size_t *got)
{
    (void)ns;
    static const char dma[] = "net0 confined-by=iommu0\nnet1 unconfined\n";
    size_t n = sizeof dma - 1 < size ? sizeof dma - 1 : size;
    if (strcmp(path, "/dev/net/dma"))
        return -1;
    memcpy(buffer, dma, n);
    *got = n;
    return 0;
}

int32_t ns_connect(struct ns *ns, const char *path, struct handle *out)
{
    (void)ns;
    (void)path;
    return vx_duplicate(w.service, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL, out) == VX_OK
               ? 0
               : -1;
}

static void net_run(void)
{
    for (unsigned i = 0; i < 100; i++) {
        run();
        if (dispatch_step(&net.loop, 1) != VX_OK)
            break;
    }
}

static void open_cards(const char *card)
{
    instance();
    memset(&rge, 0, sizeof rge);
    memset(nics, 0, sizeof nics);
    memset(&seen, 0, sizeof seen);
    seen.card = card;
    serve(&driver);
    port_close(&client); // net is the only client
    CHECK(dispatch_init(&net.loop, &(struct dispatch_config){.now = world_clock}) == VX_OK);
    nic_open(nullptr);
    net_run();
}

// A link still being negotiated as net starts: configured when it comes up, and
// as ipifc/0, though the card is net1.
static void test_link_comes_up(void)
{
    power_on();
    open_cards("net1");
    CHECK(said("net: net1 open, link down") && !seen.links && !seen.added);
    CHECK(nic_waiting() == false);
    model_negotiated();
    net_run();
    CHECK(seen.links == 1 && seen.added == 1 && seen.link[0].index == 0 && seen.link[0].up);
    CHECK(seen.link[0].mac[0] == 0x00 && seen.link[0].mac[5] == 0x66);
    CHECK(said("net: net1 is ipifc/0"));
    // Frames go by the interface, both ways.
    uint8_t frame[64] = {9};
    nic_send(0, frame, sizeof frame);
    net_run();
    CHECK(model.sent_length == sizeof frame && model.sent[0] == 9);
    nic_send(1, frame, sizeof frame); // an interface with no card
    CHECK(arrives(frame, sizeof frame));
    net_run();
    CHECK(seen.inputs == 1 && seen.input_index == 0);
    // Lost and found again: said, and the interface the same.
    model_unplugged_wire();
    net_run();
    CHECK(seen.links == 2 && !seen.link[1].up && seen.link[1].index == 0);
    model_negotiated();
    net_run();
    CHECK(seen.links == 3 && seen.link[2].up && seen.link[2].index == 0);
    // More than a ring of sends while the link is watched: none is stuck.
    unsigned before = model.frames_sent;
    for (unsigned i = 0; i < 2 * PORT_DEPTH; i++)
        nic_send(0, frame, sizeof frame);
    net_run();
    CHECK(model.frames_sent == before + 2 * PORT_DEPTH && !nic_dropped(0));
}

// The link comes back with every place but the watch's taken by sends the chip
// still holds, and net sends on hearing of it: the link is still watched after.
static void test_watch_survives_a_full_ring(void)
{
    power_on();
    open_cards("net0");
    model_negotiated();
    net_run();
    model.silent = true;
    uint8_t frame[64] = {};
    for (unsigned i = 0; i < SENDS - 1; i++)
        nic_send(0, frame, sizeof frame);
    net_run();
    model_unplugged_wire();
    net_run();
    CHECK(seen.links == 2);
    seen.greets = true;
    model.silent = false;
    model_negotiated();
    model_transmit();
    net_run();
    CHECK(seen.links == 3 && seen.link[2].up);
    model_unplugged_wire();
    net_run();
    CHECK(seen.links == 4 && !seen.link[3].up);
}

static void test_link_up_at_open(void)
{
    power_on();
    open_cards("net0");
    model_negotiated();
    net_run();
    CHECK(seen.links == 1 && seen.link[0].up);
    // The next instance of net finds it up.
    open_cards("net0");
    CHECK(seen.links == 1 && seen.link[0].up && said("net: net0 open, link up"));
}

int main(void)
{
    test_link_comes_up();
    test_watch_survives_a_full_ring();
    test_link_up_at_open();
    return TEST_RESULT();
}
