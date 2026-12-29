// SPDX-License-Identifier: BSD-2-Clause
// The codec: the layout of system §3.2, round trips, and each way a message is
// refused.
#include <stdlib.h>
#include <rt/test.h>
#include <sysfake/fake.h>
#include "values.h"

static uint8_t buffer[WIRE_MAX + 16] __attribute__((aligned(8)));
static uint8_t copy[WIRE_MAX + 16] __attribute__((aligned(8)));

static struct wire_message message(uint8_t *data)
{
    return (struct wire_message){.data = data, .capacity = WIRE_MAX};
}

// ---- the layout, byte by byte ----

static void test_golden(void)
{
    struct all_test_note_request note = {STR("hi")};
    struct wire_message m = message(buffer);
    memset(buffer, 0xee, 64);
    CHECK(!wire_encode(&m,
                       &(struct wire_header){.kind = WIRE_REQUEST, .ordinal = 0x0102030405060708},
                       &all_test_note_request_type, &note, nullptr));
    static const uint8_t expected[] = {
        0,   0,   0,   0,   1,   1,   0,   0,   8, 7, 6, 5, 4, 3, 2, 1, // header
        2,   0,   0,   0,   0,   0,   0,   0,                           // count
        255, 255, 255, 255, 255, 255, 255, 255,                         // present
        'h', 'i', 0,   0,   0,   0,   0,   0,
    };
    CHECK(m.size == sizeof expected && !memcmp(buffer, expected, sizeof expected));
}

// ---- round trips ----

static struct wire_message encoded(const struct wire_type *type, const void *value)
{
    struct wire_message m = message(buffer);
    enum wire_error error =
        wire_encode(&m, &(struct wire_header){.txid = 9, .kind = WIRE_REQUEST, .ordinal = 1}, type,
                    value, nullptr);
    CHECK(!error);
    return m;
}

static struct wire_message copied(struct wire_message m)
{
    memcpy(copy, m.data, m.size);
    m.data = copy;
    return m;
}

static void test_round_trip(void)
{
    struct wire_message m = encoded(&all_everything_type, everything());
    struct wire_message c = copied(m);
    void *body;
    CHECK(!wire_decode_body(&c, &all_everything_type, &body));
    const struct all_everything *v = body, *was = everything();
    CHECK(v->b && v->u1 == 0x11 && v->u9 == was->u9 && v->s8 == -4 && v->sign == ALL_SIGN_MINUS);
    CHECK(v->text.count == 4 && !memcmp(v->text.data, "text", 4));
    CHECK(!v->otext.data && !v->otext.count);
    CHECK(v->oblob.data && !v->oblob.count);
    CHECK(v->pairs.count == 2 && v->pairs.data[1].big == 5);
    CHECK(v->nested.count == 3 && v->nested.data[0].data[2] == 3 && !v->nested.data[1].count);
    CHECK(v->names.data[2].count == was->names.data[2].count);
    CHECK(v->shapes.data[1].circle->radius == 42 &&
          v->shapes.data[3].label->color == ALL_COLOR_BLUE);
    CHECK(v->oshape->tag == ALL_SHAPE_LABEL && !v->shape.circle == false);
    CHECK(v->opair->tail == 3 && *v->onumber == 5 && !v->holes.data[1] && *v->holes.data[2] == 9);
    // Canonical: what was decoded encodes to the same bytes.
    static uint8_t again[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message n = message(again);
    CHECK(!wire_encode(&n, &(struct wire_header){.txid = 9, .kind = WIRE_REQUEST, .ordinal = 1},
                       &all_everything_type, v, nullptr));
    CHECK(n.size == m.size && !memcmp(again, buffer, m.size));
    // Cut anywhere, it is refused.
    for (size_t size = 0; size < m.size; size += 8) {
        uint8_t *exact = malloc(size ? size : 1);
        memcpy(exact, buffer, size);
        struct wire_message cut = {.data = exact, .size = size, .capacity = size};
        CHECK(wire_decode_body(&cut, &all_everything_type, &body) != WIRE_OK && !body);
        free(exact);
    }
}

// ---- refusals ----

// The offsets of the out-of-line objects, from a decoded copy.
static size_t offset_of(const void *p)
{
    return (size_t)((const uint8_t *)p - copy);
}

static struct wire_message sample;
static const struct all_everything *view;

static void make_sample(void)
{
    sample = encoded(&all_everything_type, everything());
    static uint8_t keep[WIRE_MAX] __attribute__((aligned(8)));
    memcpy(keep, buffer, sample.size);
    sample.data = keep;
    struct wire_message c = copied(sample);
    void *body;
    CHECK(!wire_decode_body(&c, &all_everything_type, &body));
    view = body;
}

// Decodes the sample with `n` bytes at `at` replaced.
static enum wire_error patched(size_t at, uint64_t value, size_t n)
{
    static uint8_t bad[WIRE_MAX] __attribute__((aligned(8)));
    memcpy(bad, sample.data, sample.size);
    memcpy(bad + at, &value, n);
    struct wire_message m = {.data = bad, .size = sample.size, .capacity = WIRE_MAX};
    void *body;
    return wire_decode_body(&m, &all_everything_type, &body);
}

#define FIELD(f) (WIRE_HEADER + offsetof(struct all_everything, f))

static void test_refused_body(void)
{
    make_sample();
    // Padding: in a struct, at a struct's end, after bytes, in an element.
    CHECK(patched(FIELD(b) + 1, 0, 1) == WIRE_OK);
    CHECK(patched(FIELD(mode) + 2, 1, 1) == WIRE_BAD_PADDING);
    CHECK(patched(offset_of(view->text.data) + 4, 1, 1) == WIRE_BAD_PADDING);
    CHECK(patched(offset_of(view->pairs.data) + 1, 1, 1) == WIRE_BAD_PADDING);
    CHECK(patched(offset_of(view->pairs.data) + 17, 1, 1) == WIRE_BAD_PADDING);
    CHECK(patched(offset_of(view->flags.data) + 3, 1, 1) == WIRE_BAD_PADDING);
    // Markers.
    CHECK(patched(FIELD(text) + 8, 1, 8) == WIRE_BAD_MARKER);
    CHECK(patched(FIELD(text) + 8, 0, 8) == WIRE_BAD_MARKER);
    CHECK(patched(FIELD(pairs) + 8, 0, 8) == WIRE_BAD_MARKER);
    CHECK(patched(FIELD(opair), 1, 8) == WIRE_BAD_MARKER);
    CHECK(patched(FIELD(shape) + 8, 0, 8) == WIRE_BAD_MARKER);
    // Counts.
    CHECK(patched(FIELD(text), WIRE_MAX, 8) == WIRE_BAD_COUNT);
    CHECK(patched(FIELD(pairs), UINT64_C(1) << 61, 8) == WIRE_BAD_COUNT);
    CHECK(patched(FIELD(names), UINT64_MAX, 8) == WIRE_BAD_COUNT);
    CHECK(patched(FIELD(otext), 1, 8) == WIRE_BAD_COUNT);
    // Tags.
    CHECK(patched(FIELD(shape), 0, 8) == WIRE_BAD_TAG);
    CHECK(patched(FIELD(shape), 5, 8) == WIRE_BAD_TAG);
    CHECK(patched(offset_of(view->shapes.data), UINT64_C(1) << 32 | 1, 8) == WIRE_BAD_TAG);
    // Values.
    CHECK(patched(FIELD(b), 2, 1) == WIRE_BAD_VALUE);
    CHECK(patched(FIELD(color), 0, 1) == WIRE_BAD_VALUE);
    CHECK(patched(FIELD(color), 4, 1) == WIRE_BAD_VALUE);
    CHECK(patched(FIELD(sign), 1, 2) == WIRE_BAD_VALUE);
    CHECK(patched(FIELD(mode), 2, 2) == WIRE_BAD_VALUE);
    CHECK(patched(offset_of(view->flags.data), 2, 1) == WIRE_BAD_VALUE);
    CHECK(patched(offset_of(view->colors.data), 9, 1) == WIRE_BAD_VALUE);
    // UTF-8: stray and missing continuations, overlong forms, surrogates, too high.
    size_t text = offset_of(view->text.data);
    static const uint32_t bad[] = {0x80,
                                   0xc0 | 0xaf << 8,
                                   0xc1 | 0xbf << 8,
                                   0xc3 | 0x41 << 8,
                                   0xe0 | 0x80 << 8 | 0x80 << 16,
                                   0xed | 0xa0 << 8 | 0x80 << 16,
                                   0xf0 | 0x80 << 8 | 0x80 << 16 | 0x80u << 24,
                                   0xf4 | 0x90 << 8 | 0x80 << 16 | 0x80u << 24,
                                   0xf5 | 0x80 << 8 | 0x80 << 16 | 0x80u << 24,
                                   0xff,
                                   0x41414100 | 0xc3000000u};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++)
        CHECK(patched(text, bad[i], 4) == WIRE_BAD_UTF8);
    CHECK(patched(text, 0xf4 | 0x8f << 8 | 0xbf << 16 | 0xbfu << 24, 4) == WIRE_OK);
    CHECK(patched(text, 0, 4) == WIRE_OK); // U+0000 is UTF-8
    // Bytes left over, and a length that is not in eights.
    void *body;
    struct wire_message m = copied(sample);
    m.size += 8;
    memset(copy + sample.size, 0, 8);
    CHECK(wire_decode_body(&m, &all_everything_type, &body) == WIRE_BAD_TRAILING);
    m = copied(sample);
    m.size -= 4;
    CHECK(wire_decode_body(&m, &all_everything_type, &body) == WIRE_BAD_SIZE);
    // A handle too many.
    m = copied(sample);
    m.handles.count = 1;
    CHECK(wire_decode_body(&m, &all_everything_type, &body) == WIRE_BAD_HANDLES);
}

static void test_refused_header(void)
{
    struct all_test_note_request note = {STR("x")};
    struct wire_message m = encoded(&all_test_note_request_type, &note);
    struct wire_header h, good;
    CHECK(!wire_decode_header(&m, &good) && good.txid == 9);
    static const struct {
        size_t at;
        uint8_t value;
    } bad[] = {{4, 0}, {4, 4}, {5, 0}, {5, 2}, {6, 1}, {6, 2}, {6, 4}, {7, 0x80}};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        struct wire_message c = copied(m);
        copy[bad[i].at] = bad[i].value;
        CHECK(wire_decode_header(&c, &h) == WIRE_BAD_HEADER);
    }
    // An event has no txid and no handles.
    struct wire_message c = copied(m);
    copy[4] = WIRE_EVENT;
    CHECK(wire_decode_header(&c, &h) == WIRE_BAD_HEADER);
    memset(copy, 0, 4);
    CHECK(wire_decode_header(&c, &h) == WIRE_OK);
    c.handles.count = 1;
    CHECK(wire_decode_header(&c, &h) == WIRE_BAD_HEADER);
    // Sizes.
    c = copied(m);
    c.size = 8;
    CHECK(wire_decode_header(&c, &h) == WIRE_BAD_SIZE);
    c.size = 20;
    CHECK(wire_decode_header(&c, &h) == WIRE_BAD_SIZE);
    c.size = WIRE_MAX + 8;
    CHECK(wire_decode_header(&c, &h) == WIRE_BAD_SIZE);
    c.size = WIRE_MAX;
    CHECK(wire_decode_header(&c, &h) == WIRE_OK);
}

static void test_refused_handles(void)
{
    vx_fake_reset();
    struct handle e;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    struct wire_handles from = {};
    struct all_holder holder = {.number = 1};
    struct all_test_take_request take = {.holder = &holder};
    take.first = wire_put(&from, e);
    struct handle second;
    CHECK(vx_endpoint_create(&second) == VX_OK);
    holder.kept = wire_put(&from, second);
    struct wire_message m = message(buffer);
    CHECK(!wire_encode(&m, &(struct wire_header){.txid = 1, .kind = WIRE_REQUEST},
                       &all_test_take_request_type, &take, &from));
    CHECK(m.handles.count == 2 && m.handles.handle[0].value == e.value);
    void *body;
    struct wire_message c = copied(m);
    CHECK(!wire_decode_body(&c, &all_test_take_request_type, &body));
    const struct all_test_take_request *got = body;
    CHECK(got->first.slot == 1 && !got->maybe.slot && got->holder->kept.slot == 2);
    c = copied(m);
    c.handles.count = 1;
    CHECK(wire_decode_body(&c, &all_test_take_request_type, &body) == WIRE_BAD_HANDLES);
    c = copied(m);
    c.handles.count = 3;
    CHECK(wire_decode_body(&c, &all_test_take_request_type, &body) == WIRE_BAD_HANDLES);
    // The marker is 0 or all ones, and 0 only if optional.
    size_t first = WIRE_HEADER + offsetof(struct all_test_take_request, first);
    c = copied(m);
    memset(copy + first, 0, 4);
    CHECK(wire_decode_body(&c, &all_test_take_request_type, &body) == WIRE_BAD_MARKER);
    c = copied(m);
    copy[first] = 1;
    CHECK(wire_decode_body(&c, &all_test_take_request_type, &body) == WIRE_BAD_MARKER);
    wire_handles_close(&m.handles);
    CHECK(vx_fake_handles() == 0);
}

static void test_error_replies(void)
{
    struct wire_message m = message(buffer);
    int32_t code;
    CHECK(!wire_encode_error(&m, 3, 4, ALL_PROBLEM_LATER) && m.size == WIRE_HEADER + 8);
    CHECK(!wire_decode_error(&m, &all_problem_type, &code) && code == ALL_PROBLEM_LATER);
    CHECK(wire_decode_error(&m, nullptr, &code) == WIRE_BAD_VALUE);
    CHECK(!wire_encode_error(&m, 3, 4, -(int32_t)VX_UNSUPPORTED));
    CHECK(!wire_decode_error(&m, nullptr, &code) && code == -(int32_t)VX_UNSUPPORTED);
    CHECK(wire_encode_error(&m, 3, 4, 0) == WIRE_BAD_VALUE);
    static const int32_t bad[] = {0, 3, -1000, INT32_MIN};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        CHECK(!wire_encode_error(&m, 3, 4, 1));
        memcpy(buffer + WIRE_HEADER, &bad[i], 4);
        CHECK(wire_decode_error(&m, &all_problem_type, &code) == WIRE_BAD_VALUE);
    }
    CHECK(!wire_encode_error(&m, 3, 4, 1));
    buffer[WIRE_HEADER + 4] = 1;
    CHECK(wire_decode_error(&m, &all_problem_type, &code) == WIRE_BAD_PADDING);
    m.size += 8;
    CHECK(wire_decode_error(&m, &all_problem_type, &code) == WIRE_BAD_TRAILING);
}

// What cannot be decoded is not encoded.
static enum wire_error refused(const struct all_everything *v)
{
    struct wire_message m = message(buffer);
    return wire_encode(&m, &(struct wire_header){.txid = 1, .kind = WIRE_REQUEST},
                       &all_everything_type, v, nullptr);
}

static void test_refused_values(void)
{
    struct all_everything v = *everything();
    v.color = (enum all_color)7;
    CHECK(refused(&v) == WIRE_BAD_VALUE);
    v = *everything();
    v.mode = 8;
    CHECK(refused(&v) == WIRE_BAD_VALUE);
    v = *everything();
    v.text = (struct wire_string){1, "\xc0"};
    CHECK(refused(&v) == WIRE_BAD_UTF8);
    v.text = (struct wire_string){1, nullptr};
    CHECK(refused(&v) == WIRE_BAD_COUNT);
    v = *everything();
    v.shape.tag = 9;
    CHECK(refused(&v) == WIRE_BAD_TAG);
    v.shape = (struct all_shape){.tag = ALL_SHAPE_CIRCLE};
    CHECK(refused(&v) == WIRE_BAD_MARKER);
    v = *everything();
    static uint8_t big[WIRE_MAX];
    v.blob = (struct wire_bytes){sizeof big, big};
    CHECK(refused(&v) == WIRE_BAD_SIZE);
    v.blob.count = UINT64_MAX;
    CHECK(refused(&v) == WIRE_BAD_SIZE);
    v = *everything();
    v.pairs.count = UINT64_C(1) << 62;
    CHECK(refused(&v) == WIRE_BAD_SIZE);
    // A zeroed string is an empty one; a zeroed optional one is absent.
    v = *everything();
    v.text = (struct wire_string){};
    CHECK(refused(&v) == WIRE_OK);
}

int main(void)
{
    test_golden();
    test_round_trip();
    test_refused_body();
    test_refused_header();
    test_refused_handles();
    test_error_replies();
    test_refused_values();
    for (int e = WIRE_OK; e <= WIRE_BAD_TRAILING; e++)
        CHECK(*wire_error_text((enum wire_error)e) != '?');
    return TEST_RESULT();
}
