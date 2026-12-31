// SPDX-License-Identifier: BSD-2-Clause
#include <claim/provider.h>
#include <rt/test.h>
#include <sysfake/fake.h>

// A model provider: two domains, one clock, one reset line.
static struct {
    bool on[2];
    uint64_t hz;
    unsigned asserts, deasserts, slept;
    bool asserted, stuck;
} hw;

static bool has(void *, enum claim_kind kind, uint32_t id)
{
    return (kind == CLAIM_POWER && id < 2) || (kind == CLAIM_CLOCK && !id) ||
           (kind == CLAIM_RESET && !id);
}

static bool power(void *, uint32_t id, bool on)
{
    if (hw.stuck)
        return false;
    hw.on[id] = on;
    return true;
}

static uint64_t rate(void *, uint32_t)
{
    return hw.hz;
}

static bool set_rate(void *, uint32_t, uint64_t hz)
{
    if (!hz || hz > 1000000)
        return false;
    hw.hz = hz;
    return true;
}

static bool line(void *, uint32_t, bool asserted)
{
    hw.asserted = asserted;
    hw.asserts += asserted;
    hw.deasserts += !asserted;
    return true;
}

static void sleep_us(void *, uint32_t us)
{
    hw.slept += us;
}

static const struct claim_hw model = {has, power, rate, set_rate, line, sleep_us, nullptr};

static struct handle self, endpoint;
static struct claim_server server;
static struct session_client consumer[3];

static void serve(void *, struct handle)
{
    while (session_server_receive(&server.carriage, 1) == VX_OK) {
    }
}

static struct wire_client *take(unsigned i, enum claim_kind kind, uint32_t id)
{
    static struct handle badge[3];
    CHECK(vx_badge_create(endpoint, claim_cookie(kind, id), &badge[i]) == VX_OK);
    session_client_init(&consumer[i], &(struct session_client_config){.self = self,
                                                                      .service = badge[i],
                                                                      .protocol = &claim_protocol,
                                                                      .half = SESSION_HALF_MIN});
    return &consumer[i].wire;
}

static void drop(unsigned i)
{
    session_client_close(&consumer[i]);
    serve(nullptr, (struct handle){});
}

static int32_t enable(struct wire_client *c)
{
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    return claim_enable(c, &reply, 0);
}

static int32_t disable(struct wire_client *c)
{
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    return claim_disable(c, &reply, 0);
}

static int32_t set(struct wire_client *c, uint64_t hz)
{
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    return claim_set_rate(c, &(struct claim_set_rate_request){.hz = hz}, &reply, 0);
}

static int32_t pulse(struct wire_client *c, uint32_t us)
{
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    return claim_pulse(c, &(struct claim_pulse_request){.us = us}, &reply, 0);
}

static void world(void)
{
    vx_fake_reset();
    hw = (typeof(hw)){.hz = 100};
    CHECK(vx_endpoint_create(&self) == VX_OK);
    CHECK(vx_endpoint_create(&endpoint) == VX_OK);
    vx_fake_serve(endpoint, serve, nullptr);
    claim_server_init(&server, self, endpoint, &model);
}

static void test_power(void)
{
    world();
    struct wire_client *a = take(0, CLAIM_POWER, 0), *b = take(1, CLAIM_POWER, 0);
    CHECK(enable(a) == 0 && hw.on[0] && !hw.on[1]);
    CHECK(enable(b) == 0 && enable(b) == 0); // once, however often asked
    unsigned on;
    CHECK(claim_holders(&server, CLAIM_POWER, 0, &on) == 2 && on == 2);
    CHECK(disable(a) == 0 && hw.on[0]);
    CHECK(disable(a) == 0 && hw.on[0]); // it has none to give
    CHECK(disable(b) == 0 && !hw.on[0]);
    // A consumer that goes takes its share: the last one, the power.
    CHECK(enable(a) == 0 && enable(b) == 0);
    drop(0);
    CHECK(hw.on[0]);
    drop(1);
    CHECK(!hw.on[0] && !claim_holders(&server, CLAIM_POWER, 0, nullptr));
    // One that only holds a claim does not keep it on.
    a = take(0, CLAIM_POWER, 1);
    b = take(1, CLAIM_POWER, 1);
    CHECK(set(a, 5) == CLAIM_ERROR_UNSUPPORTED && enable(b) == 0 && disable(b) == 0 && !hw.on[1]);
    hw.stuck = true;
    CHECK(enable(a) == CLAIM_ERROR_UNAVAILABLE);
}

static void test_clock_and_reset(void)
{
    world();
    struct wire_client *a = take(0, CLAIM_CLOCK, 0);
    CHECK(set(a, 200) == 0 && hw.hz == 200);
    CHECK(set(a, 0) == CLAIM_ERROR_RANGE);
    struct wire_client *b = take(1, CLAIM_CLOCK, 0);
    CHECK(enable(b) == CLAIM_ERROR_UNSUPPORTED); // attaches
    CHECK(set(a, 300) == CLAIM_ERROR_BUSY && hw.hz == 200);
    drop(1);
    CHECK(set(a, 300) == 0 && hw.hz == 300);

    struct wire_client *r = take(2, CLAIM_RESET, 0);
    CHECK(pulse(r, 10) == 0 && hw.asserts == 1 && hw.deasserts == 1 && hw.slept == 10);
    CHECK(pulse(r, CLAIM_PULSE_MAX_US + 1) == CLAIM_ERROR_RANGE && hw.asserts == 1);
}

static void test_no_such_thing(void)
{
    world();
    struct wire_client *a = take(0, CLAIM_POWER, 7);
    CHECK(enable(a) < 0);
    CHECK(!hw.on[0] && !hw.on[1]);
}

int main(void)
{
    test_power();
    test_clock_and_reset();
    test_no_such_thing();
    return TEST_RESULT();
}
