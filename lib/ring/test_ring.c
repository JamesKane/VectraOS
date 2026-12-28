// SPDX-License-Identifier: BSD-2-Clause
#include <ring/ring.h>
#include <rt/test.h>
#include <stdlib.h>
#include <string.h>

static const struct ring_shape records = {.slot_size = 16, .slot_count = 4, .format = 7};

static void test_shape(void)
{
    struct ring_shape s = records;
    CHECK(ring_shape_valid(&s));
    s.slot_size = 12;
    CHECK(!ring_shape_valid(&s));
    s = records;
    s.slot_count = 3;
    CHECK(!ring_shape_valid(&s));
    s = records;
    s.flags = RING_OVERWRITE | RING_BYTE_STREAM;
    CHECK(!ring_shape_valid(&s));
    s.flags = RING_BYTE_STREAM;
    s.slot_size = 8;
    CHECK(!ring_shape_valid(&s));

    alignas(8) uint8_t memory[384 + 64] = {0};
    struct ring r;
    CHECK(!ring_attach(&r, memory, sizeof memory, &records, RING_PRODUCER)); // no header
    ring_create(memory, &records);
    CHECK(ring_attach(&r, memory, sizeof memory, &records, RING_PRODUCER));
    CHECK(!ring_attach(&r, memory, sizeof memory - 1, &records, RING_PRODUCER));
    s = records;
    s.format = 8;
    CHECK(!ring_attach(&r, memory, sizeof memory, &s, RING_PRODUCER));
}

static void test_slots(void)
{
    alignas(8) uint8_t memory[384 + 64] = {0};
    ring_create(memory, &records);
    struct ring p, c;
    CHECK(ring_attach(&p, memory, sizeof memory, &records, RING_PRODUCER));
    CHECK(ring_attach(&c, memory, sizeof memory, &records, RING_CONSUMER));
    bool wake;
    CHECK(!ring_consume(&c));
    for (int round = 0; round < 3; round++) {
        for (uint64_t i = 0; i < 4; i++) {
            uint64_t *slot = ring_produce(&p);
            CHECK(slot);
            *slot = i + 10u * (unsigned)round;
            ring_publish(&p, &wake);
            CHECK(!wake);
        }
        CHECK(!ring_produce(&p)); // full
        for (uint64_t i = 0; i < 4; i++) {
            const uint64_t *slot = ring_consume(&c);
            CHECK(slot && *slot == i + 10u * (unsigned)round);
            ring_release(&c, &wake);
        }
        CHECK(!ring_consume(&c));
    }

    // A waiting consumer is told of; a producer with room does not sleep.
    CHECK(ring_wait_begin(&c));
    CHECK(!ring_wait_begin(&p));
    CHECK(ring_produce(&p));
    ring_publish(&p, &wake);
    CHECK(wake);
    ring_wait_end(&c);
    CHECK(!ring_wait_begin(&c));

    // A peer cursor that claims more than the ring holds breaks it for good.
    uint64_t wild = 1000;
    memcpy(memory, &wild, 8);
    CHECK(!ring_consume(&c) && c.broken);
    uint64_t back = 0;
    memcpy(memory, &back, 8);
    CHECK(!ring_consume(&c));
}

static void test_overwrite(void)
{
    struct ring_shape s = {.flags = RING_OVERWRITE, .slot_size = 24, .slot_count = 4};
    alignas(8) uint8_t memory[384 + 96] = {0};
    ring_create(memory, &s);
    struct ring w;
    CHECK(ring_attach(&w, memory, sizeof memory, &s, RING_PRODUCER));
    struct ring_reader rd;
    CHECK(ring_reader_attach(&rd, memory, sizeof memory, &s));
    uint64_t record[2];
    CHECK(!ring_read(&rd, record));
    for (uint64_t i = 0; i < 10; i++) {
        uint64_t value[2] = {i, ~i};
        ring_write(&w, value, sizeof value);
    }
    // Lapped: the reader gets the last four and counts the rest.
    for (uint64_t i = 6; i < 10; i++)
        CHECK(ring_read(&rd, record) && record[0] == i && record[1] == ~i);
    CHECK(!ring_read(&rd, record) && rd.dropped == 6);

    CHECK(ring_reader_attach(&rd, memory, sizeof memory, &s));
    CHECK(ring_read(&rd, record) && record[0] == 6); // starts at the oldest

    ring_write(&w, "ab", 2); // a short payload is zero-filled
    while (ring_read(&rd, record)) {
    }
    CHECK(record[0] == ('a' | 'b' << 8) && record[1] == 0);
}

static void test_stream(void)
{
    struct ring_shape s = {.flags = RING_BYTE_STREAM, .slot_size = 16, .slot_count = 4};
    alignas(8) uint8_t memory[384 + 64] = {0};
    ring_create(memory, &s);
    struct ring p, c;
    CHECK(ring_attach(&p, memory, sizeof memory, &s, RING_PRODUCER));
    CHECK(ring_attach(&c, memory, sizeof memory, &s, RING_CONSUMER));
    static const char text[] = "the quick brown fox jumps over the lazy dog";
    char got[sizeof text] = {0};
    bool wake, end = false;
    size_t sent = 0, received = 0;
    bool closed = false;
    while (!end) {
        sent += ring_stream_write(&p, text + sent, sizeof text - sent, &wake);
        if (sent == sizeof text && !closed)
            closed = ring_stream_end(&p, &wake);
        // Read in small pieces, across slot boundaries.
        received += ring_stream_read(&c, got + received, 5, &end, &wake);
    }
    CHECK(received == sizeof text && !memcmp(got, text, sizeof text));

    uint32_t bad[2] = {100, 0};
    uint8_t *slot = ring_produce(&p);
    CHECK(slot);
    memcpy(slot, bad, sizeof bad);
    ring_publish(&p, &wake);
    CHECK(ring_stream_read(&c, got, 4, &end, &wake) == 0 && c.broken);
}

int main(void)
{
    test_shape();
    test_slots();
    test_overwrite();
    test_stream();
    return TEST_RESULT();
}
