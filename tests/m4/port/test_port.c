// SPDX-License-Identifier: BSD-2-Clause
#include <port/kit.h>
#include <rt/string.h>
#include <rt/test.h>
#include <sysfake/fake.h>

static struct handle self, endpoint, service;
static struct port_server server;
static struct port client;

static struct {
    struct port_io *held[PORT_DEPTH * 2];
    unsigned holding, allocated, released;
    bool refuse;
} device;

static void host_info(void *, uint64_t *a, uint64_t *b, uint64_t *c)
{
    *a = 2048;
    *b = 512;
    *c = 1;
}

// Device addresses that are not the memory's: two pieces, to see them cut.
static int32_t host_allocate(void *, uint32_t pages, struct handle *memory,
                             struct vx_segment *segment, unsigned *segments, uint8_t **)
{
    if (device.refuse || vx_mem_create(pages, VX_MEM_EAGER, 0, memory) != VX_OK)
        return PORT_ERROR_BUDGET;
    device.allocated++;
    segment[0] = (struct vx_segment){0x10000, VX_PAGE_SIZE};
    segment[1] = (struct vx_segment){0x90000, (uint64_t)(pages - 1) * VX_PAGE_SIZE};
    *segments = pages > 1 ? 2 : 1;
    return 0;
}

static void host_release(void *, struct handle memory, const struct vx_segment *, unsigned,
                         uint32_t, uint8_t *)
{
    device.released++;
    CHECK(vx_close(&memory) == VX_OK);
}

static void host_issue(void *, struct port_io *io)
{
    device.held[device.holding++] = io;
}

// What a host holds itself is completed when the client goes.
static void host_cancel(void *, unsigned of)
{
    for (unsigned i = device.holding; i-- > 0;) {
        if (device.held[i]->op == 9 && device.held[i]->client == of) {
            port_complete(&server, device.held[i], PORT_ERROR_ABORTED, 0);
            device.held[i] = device.held[--device.holding];
        }
    }
}

static const struct port_host_ops host = {host_info,  host_allocate, host_release,
                                          host_issue, host_cancel,   nullptr};

static void pump(void)
{
    while (session_server_receive(&server.carriage, 1) == VX_OK) {
    }
}

static void serve(void *, struct handle)
{
    pump();
}

static void finish(unsigned i, int32_t status, uint32_t count)
{
    port_complete(&server, device.held[i], status, count);
    device.held[i] = device.held[--device.holding];
}

static void world(void)
{
    vx_fake_reset();
    memset(&device, 0, sizeof device);
    CHECK(vx_endpoint_create(&self) == VX_OK);
    CHECK(vx_endpoint_create(&endpoint) == VX_OK);
    vx_fake_serve(endpoint, serve, nullptr);
    port_server_init(&server, self, endpoint, &host);
    CHECK(vx_badge_create(endpoint, 7, &service) == VX_OK);
    CHECK(port_open(&client, self, service) == 0);
}

static void test_transfers(void)
{
    world();
    uint64_t a, b, c;
    CHECK(port_info(&client, &a, &b, &c) == 0 && a == 2048 && b == 512 && c == 1);
    unsigned n = 9;
    uint8_t *at = nullptr;
    CHECK(port_buffer(&client, 4, &n, &at) == 0 && n == 0 && at);
    CHECK(port_buffer(&client, PORT_PAGES + 1, &n, &at) == PORT_ERROR_INVALID);
    device.refuse = true;
    CHECK(port_buffer(&client, 1, &n, &at) == PORT_ERROR_BUDGET);
    device.refuse = false;

    // A range across the two pieces is cut to it.
    CHECK(port_submit(&client, 2, 100, 0, VX_PAGE_SIZE - 512, 1024, 42));
    port_poll(&server, 0);
    CHECK(device.holding == 1 && device.held[0]->op == 2 && device.held[0]->offset == 100);
    CHECK(device.held[0]->segments == 2 && device.held[0]->segment[0].address == 0x10000 + 3584);
    CHECK(device.held[0]->segment[0].length == 512 &&
          device.held[0]->segment[1].address == 0x90000);
    CHECK(device.held[0]->segment[1].length == 512);
    struct queue_cqe done;
    CHECK(!port_reap(&client, &done));
    finish(0, 0, 1024);
    CHECK(port_wait(&client, &done, 1) && done.tag == 42 && !done.status && done.count == 1024);

    // Past the buffer, or no such buffer: an error, and the device never hears.
    CHECK(port_submit(&client, 1, 0, 0, 4 * VX_PAGE_SIZE - 512, 1024, 1));
    CHECK(port_submit(&client, 1, 0, 0, UINT32_MAX, 2, 2));
    client.id[0] = 3;
    CHECK(port_submit(&client, 1, 0, 0, 0, 512, 3));
    port_poll(&server, 0);
    CHECK(!device.holding);
    for (uint64_t tag = 1; tag <= 3; tag++)
        CHECK(port_reap(&client, &done) && done.tag == tag && done.status == PORT_ERROR_INVALID);
}

static void test_depth_and_death(void)
{
    world();
    unsigned n;
    uint8_t *at;
    CHECK(port_buffer(&client, 1, &n, &at) == 0);
    for (unsigned i = 0; i < PORT_DEPTH; i++)
        CHECK(port_submit(&client, 1, i, n, 0, 512, i));
    CHECK(!port_submit(&client, 1, 0, n, 0, 512, 99));
    port_poll(&server, 0);
    CHECK(device.holding == PORT_DEPTH);
    // Each completes once, in any order.
    unsigned seen = 0;
    for (unsigned i = 0; i < PORT_DEPTH; i++) {
        struct queue_cqe done;
        finish(device.holding / 2, 0, 512);
        CHECK(port_reap(&client, &done) && !(seen & 1u << done.tag));
        seen |= 1u << done.tag;
    }
    CHECK(seen == (1u << PORT_DEPTH) - 1);

    // The client goes with work at the device: its buffer is the device's
    // until that ends, and only then given back.
    CHECK(port_submit(&client, 1, 0, n, 0, 512, 5));
    port_poll(&server, 0);
    CHECK(device.holding == 1);
    port_close(&client);
    pump();
    CHECK(device.allocated == 1 && !device.released);
    // The place is not taken again while it drains.
    CHECK(server.client[0].open && !server.client[0].session);
    finish(0, 0, 512);
    CHECK(device.released == 1 && !server.client[0].open);
    CHECK(port_open(&client, self, service) == 0);
}

static void test_cancel(void)
{
    world();
    unsigned n;
    uint8_t *at;
    CHECK(port_buffer(&client, 1, &n, &at) == 0);
    CHECK(port_submit(&client, 9, 0, n, 0, 512, 1) && port_submit(&client, 9, 0, n, 512, 512, 2));
    port_poll(&server, 0);
    CHECK(device.holding == 2);
    port_close(&client);
    pump();
    CHECK(!device.holding && device.released == 1 && !server.client[0].open);
}

static void test_places_and_gone(void)
{
    world();
    unsigned n;
    uint8_t *at;
    CHECK(port_buffer(&client, 1, &n, &at) == 0);
    CHECK(port_submit(&client, 1, 0, n, 0, 512, 7));
    port_poll(&server, 0);
    port_close(&client);
    pump();
    // The place draining is not in the way of the others.
    struct handle other = {};
    CHECK(vx_badge_create(endpoint, 8, &other) == VX_OK);
    CHECK(port_open(&client, self, other) == 0);
    CHECK(port_buffer(&client, 1, &n, &at) == 0);
    finish(0, 0, 512);
    CHECK(device.released == 1);

    // The host ends the session with work owed: each completes, once, gone.
    CHECK(port_submit(&client, 1, 0, n, 0, 512, 1) && port_submit(&client, 1, 1, n, 0, 512, 2));
    for (unsigned i = 0; i < PORT_CLIENTS; i++)
        if (server.session[i].cookie)
            session_end(&server.session[i]);
    struct queue_cqe done;
    unsigned seen = 0;
    while (port_wait(&client, &done, 1)) {
        CHECK(done.status == PORT_ERROR_GONE && !(seen & 1u << done.tag));
        seen |= 1u << done.tag;
    }
    CHECK(seen == 6 && !client.outstanding && !port_submit(&client, 1, 0, n, 0, 512, 3));
    port_close(&client);
}

int main(void)
{
    test_places_and_gone();
    test_cancel();
    test_transfers();
    test_depth_and_death();
    return TEST_RESULT();
}
