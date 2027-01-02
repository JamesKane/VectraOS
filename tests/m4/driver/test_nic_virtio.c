// SPDX-License-Identifier: BSD-2-Clause
// net over a driver that reports no link changes (virtio-net): its card is
// given an interface as it is found, up or down.
#define vx_main virtio_main
#define net virtio_card // net's own state has the name
#include "../../../drivers/virtio-net/net.c"
#undef net
#include "world.h"
#undef RECEIVES // the driver's; net has its own
#undef SENDS
#include "../../../services/net/nic.c"

struct net net;

static unsigned links, up_links, index_given;

bool net_add_interface(unsigned index)
{
    (void)index;
    return true;
}

void net_link(unsigned index, const uint8_t mac[INET_MAC], bool up)
{
    (void)mac;
    links++;
    up_links += up;
    index_given = index;
}

void net_input(unsigned index, const uint8_t *frame, size_t length)
{
    (void)index;
    (void)frame;
    (void)length;
}

void net_unlink(unsigned index)
{
    (void)index;
}

int32_t ns_list(struct ns *ns, const char *path, ns_entry_fn *entry, void *ctx)
{
    (void)ns;
    (void)path;
    entry(ctx, "net0", NODE_KIND_FILE);
    return 0;
}

int32_t ns_read_file(struct ns *ns, const char *path, void *buffer, size_t size, size_t *got)
{
    (void)ns;
    (void)path;
    (void)buffer;
    (void)size;
    (void)got;
    return -1; // no devmgr to say what confines a card
}

int32_t ns_connect(struct ns *ns, const char *path, struct handle *out)
{
    (void)ns;
    (void)path;
    return vx_duplicate(w.service, VX_R_GRANT | VX_R_INSPECT | VX_R_ENDPOINT_CALL, out) == VX_OK
               ? 0
               : -1;
}

static const struct driver driver = {.name = "virtio-net",
                                     .probe = probe,
                                     .status = status,
                                     .interrupted = interrupted,
                                     .quiesce = quiesce,
                                     .deadline = deadline,
                                     .expired = expired,
                                     .port = &virtio_card.port,
                                     .host = &host};

static void open_nic(bool down)
{
    device(1);
    dev.link_down = down;
    dev.features |= UINT64_C(1) << 16; // it says its link's state
    instance();
    memset(&virtio_card, 0, sizeof virtio_card);
    memset(&net, 0, sizeof net);
    memset(nics, 0, sizeof nics);
    links = up_links = 0;
    index_given = 99;
    serve(&driver);
    port_close(&client); // net is the only client
    CHECK(dispatch_init(&net.loop, &(struct dispatch_config){.now = world_clock}) == VX_OK);
    nic_open(nullptr);
    for (unsigned i = 0; i < 100; i++) {
        run();
        if (dispatch_step(&net.loop, 1) != VX_OK)
            break;
    }
}

int main(void)
{
    open_nic(false);
    CHECK(links == 1 && up_links == 1 && index_given == 0);
    open_nic(true);
    CHECK(links == 1 && !up_links && index_given == 0);
    return TEST_RESULT();
}
