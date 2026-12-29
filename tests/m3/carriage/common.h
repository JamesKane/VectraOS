// SPDX-License-Identifier: BSD-2-Clause
// A server of talk.idl and clients of it in one program, on the fake kernel. A
// waiting call is answered inside itself; a started one when the test steps the
// server.
#pragma once
#include <rt/test.h>
#include <sysfake/fake.h>
#include <talk/server.h>

struct world {
    struct handle self, endpoint;
    struct talk_server server;
    struct session_client client;
};

// Everything queued.
static void pump(struct world *w)
{
    while (session_server_receive(&w->server.carriage, 1) == VX_OK) {
    }
}

// What answers a waiting call: notices come first, then the call.
static void serve(void *ctx, struct handle lent)
{
    (void)lent;
    pump(ctx);
}

static struct handle badge_of(struct world *w, uint64_t cookie)
{
    struct handle badge = {};
    CHECK(vx_badge_create(w->endpoint, cookie, &badge) == VX_OK);
    return badge;
}

static void connect(struct world *w, struct session_client *c, struct handle service, uint32_t half)
{
    session_client_init(
        c, &(struct session_client_config){
               .self = w->self, .service = service, .protocol = &talk_protocol, .half = half});
}

static void world_init(struct world *w)
{
    vx_fake_reset();
    CHECK(vx_endpoint_create(&w->self) == VX_OK); // any handle: the fake has one space
    CHECK(vx_endpoint_create(&w->endpoint) == VX_OK);
    vx_fake_serve(w->endpoint, serve, w);
    talk_server_init(&w->server, w->self, w->endpoint);
}

static uint8_t buffer[WIRE_MAX] __attribute__((aligned(8)));

static struct wire_message reply_buffer(void)
{
    static struct wire_message m;
    wire_message_release(&m);
    m = (struct wire_message){.data = buffer, .capacity = sizeof buffer};
    return m;
}
