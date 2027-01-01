// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <gateconn/gateconn.h>

static void start(struct gc *c, enum gw_side side, uint8_t *buffer, size_t capacity, uint64_t now)
{
    *c = (struct gc){.side = side, .deadline = now + GC_OPEN_DEADLINE, .sent = now};
    gw_reader_init(&c->reader, buffer, capacity);
}

void gc_node(struct gc *c, uint8_t *buffer, size_t capacity, uint64_t now)
{
    start(c, GW_NODE, buffer, capacity, now);
    c->state = GC_WANT_MESSAGE1;
    gw_reader_limit(&c->reader, NOISE_MESSAGE1, NOISE_MESSAGE1);
}

void gc_host(struct gc *c, uint8_t *buffer, size_t capacity, const uint8_t key[NOISE_KEY],
             const uint8_t node_public[NOISE_KEY], const uint8_t ephemeral[NOISE_KEY],
             uint8_t out[GW_PREFIX + NOISE_MESSAGE1], uint64_t now)
{
    start(c, GW_HOST, buffer, capacity, now);
    noise_initiator(&c->handshake, GW_PROLOGUE, GW_PROLOGUE_LENGTH, key, node_public);
    gw_put_prefix(out, NOISE_MESSAGE1);
    // A handshake just begun cannot refuse an empty message 1.
    (void)noise_write1(&c->handshake, ephemeral, nullptr, 0, out + GW_PREFIX);
    c->state = GC_WANT_MESSAGE2;
    gw_reader_limit(&c->reader, NOISE_MESSAGE2, NOISE_MESSAGE2);
}

void gc_dial(struct gc *c, uint8_t *buffer, size_t capacity, const uint8_t message1[NOISE_MESSAGE1],
             uint8_t out[GW_PREFIX + NOISE_MESSAGE1], uint64_t now)
{
    start(c, GW_HOST, buffer, capacity, now);
    c->dialled = true;
    gw_put_prefix(out, NOISE_MESSAGE1);
    memcpy(out + GW_PREFIX, message1, NOISE_MESSAGE1);
    c->state = GC_WANT_MESSAGE2;
    gw_reader_limit(&c->reader, NOISE_MESSAGE2, NOISE_MESSAGE2);
}

void gc_keys(struct gc *c, const struct noise_transport *keys)
{
    if (c->state != GC_WANT_KEYS)
        return;
    c->keys = *keys;
    c->state = GC_WANT_REPLY;
    gw_reader_limit(&c->reader, GW_SEALED_MIN, GW_FRAME_MAX);
}

void gc_buffer(struct gc *c, uint8_t *buffer, size_t capacity)
{
    // A record may be partly here, if the peer sent on without waiting.
    if (buffer != c->reader.buffer && c->reader.prefix_have == GW_PREFIX && c->reader.have &&
        c->reader.have <= capacity)
        memcpy(buffer, c->reader.buffer, c->reader.have);
    c->reader.buffer = buffer;
    c->reader.capacity = capacity;
    if (c->state == GC_RUNNING || c->state == GC_WANT_REPLY)
        gw_reader_limit(&c->reader, GW_SEALED_MIN, GW_FRAME_MAX);
}

void gc_close(struct gc *c)
{
    noise_wipe(&c->handshake);
    crypto_wipe(&c->keys, sizeof c->keys);
    c->state = GC_CLOSED;
    c->pong_due = false;
}

static enum gc_event fail(struct gc *c, struct gc_item *item, const char *why)
{
    gc_close(c);
    *item = (struct gc_item){.why = why};
    return GC_CLOSE;
}

// An open record. GC_MORE: it was a ping or pong.
static enum gc_event record(struct gc *c, enum gw_type type, const uint8_t *body, size_t n,
                            struct gc_item *item)
{
    *item = (struct gc_item){.data = body, .length = n};
    if (c->state == GC_WANT_REQUEST) {
        if (type != GW_REQUEST)
            return fail(c, item, "the first record is not a request");
        c->state = GC_RUNNING;
        gw_reader_limit(&c->reader, GW_SEALED_MIN, GW_FRAME_MAX);
        return GC_REQUEST;
    }
    if (type == GW_PING) {
        c->pong_due = true;
        return GC_MORE;
    }
    if (type == GW_PONG)
        return GC_MORE;
    if (c->state == GC_WANT_REPLY) {
        if (type != GW_REPLY)
            return fail(c, item, "no reply first");
        c->state = GC_RUNNING;
        item->status = gw_status(body);
        item->data = body + GW_STATUS;
        item->length = n - GW_STATUS;
        return GC_REPLY;
    }
    if (type == GW_REQUEST || type == GW_REPLY)
        return fail(c, item, "a second request or reply");
    if (type == GW_EXIT) {
        item->status = gw_status(body);
        return GC_EXIT;
    }
    if (c->their_end)
        return fail(c, item, "data after its end");
    if (type == GW_END) {
        c->their_end = true;
        return GC_END;
    }
    return GC_DATA;
}

enum gc_event gc_input(struct gc *c, const uint8_t **data, size_t *n, struct gc_item *item)
{
    *item = (struct gc_item){};
    for (;;) {
        if (c->state == GC_CLOSED)
            return fail(c, item, "closed");
        // Bytes before message 2 is sent: a host has nothing to say yet.
        if (c->state == GC_WANT_ACCEPT || c->state == GC_WANT_KEYS)
            return *n ? fail(c, item, "input before message 2") : GC_MORE;
        size_t length = 0;
        enum gw_read got = gw_reader_push(&c->reader, data, n, &length);
        if (got == GW_BAD)
            return fail(c, item, "a length out of bounds");
        if (got == GW_MORE)
            return GC_MORE;
        uint8_t *m = c->reader.buffer;
        if (c->state == GC_WANT_MESSAGE1) {
            c->state = GC_WANT_ACCEPT;
            item->data = m;
            item->length = length;
            return GC_MESSAGE1;
        }
        if (c->state == GC_WANT_MESSAGE2 && c->dialled) {
            c->state = GC_WANT_KEYS;
            item->data = m;
            item->length = length;
            return GC_MESSAGE2;
        }
        if (c->state == GC_WANT_MESSAGE2) {
            size_t payload = 0;
            if (!noise_read2(&c->handshake, m, length, nullptr, 0, &payload) ||
                !noise_split(&c->handshake, &c->keys))
                return fail(c, item, "the handshake failed");
            c->state = GC_WANT_REPLY;
            gw_reader_limit(&c->reader, GW_SEALED_MIN, GW_FRAME_MAX);
            return GC_OPEN;
        }
        enum gw_type type;
        const uint8_t *body = nullptr;
        size_t body_length = 0;
        enum gw_side from = c->side == GW_HOST ? GW_NODE : GW_HOST;
        if (!gw_record_open(&c->keys.receive, from, m, length, &type, &body, &body_length))
            return fail(c, item, "a record that does not open");
        c->pings = 0;
        enum gc_event e = record(c, type, body, body_length, item);
        if (e != GC_MORE)
            return e;
    }
}

void gc_accept(struct gc *c, const uint8_t message2[NOISE_MESSAGE2],
               const struct noise_transport *keys, uint8_t out[GW_PREFIX + NOISE_MESSAGE2],
               uint64_t now)
{
    if (c->state != GC_WANT_ACCEPT)
        return;
    gw_put_prefix(out, NOISE_MESSAGE2);
    memcpy(out + GW_PREFIX, message2, NOISE_MESSAGE2);
    c->keys = *keys;
    c->sent = now;
    c->state = GC_WANT_REQUEST;
    gw_reader_limit(&c->reader, GW_SEALED_MIN, GC_REQUEST_BUFFER);
}

static bool open_for(const struct gc *c, enum gw_type type)
{
    // The host's request is what moves it on from the handshake.
    if (c->side == GW_HOST && c->state == GC_WANT_REPLY)
        return type == GW_REQUEST || type == GW_DATA || type == GW_END || type == GW_PING ||
               type == GW_PONG;
    return c->state == GC_RUNNING && type != GW_REQUEST;
}

size_t gc_send(struct gc *c, enum gw_type type, const void *body, size_t n, uint8_t *out,
               size_t capacity, uint64_t now)
{
    if (!open_for(c, type) || (c->our_end && (type == GW_DATA || type == GW_END)))
        return 0;
    size_t length = gw_record_seal(&c->keys.send, c->side, type, body, n, out, capacity);
    if (length) {
        c->sent = now;
        c->our_end |= type == GW_END;
    }
    return length;
}

size_t gc_control(struct gc *c, uint8_t *out, size_t capacity, uint64_t now)
{
    if (c->state != GC_RUNNING && c->state != GC_WANT_REPLY)
        return 0;
    if (c->pong_due) {
        size_t n = gc_send(c, GW_PONG, nullptr, 0, out, capacity, now);
        if (n)
            c->pong_due = false;
        return n;
    }
    if (now - c->sent < GC_PING_AFTER || c->pings >= GC_PINGS)
        return 0;
    size_t n = gc_send(c, GW_PING, nullptr, 0, out, capacity, now);
    if (n)
        c->pings++;
    return n;
}

const char *gc_expired(struct gc *c, uint64_t now)
{
    const char *why = nullptr;
    if (c->state == GC_CLOSED)
        return nullptr;
    if (c->state != GC_RUNNING && c->state != GC_WANT_REPLY) {
        if (now >= c->deadline)
            why = "no request in time";
    } else if (c->pings >= GC_PINGS && now - c->sent >= GC_PING_AFTER) {
        why = "no answer to pings";
    }
    if (why)
        gc_close(c);
    return why;
}

uint64_t gc_deadline(const struct gc *c)
{
    if (c->state == GC_CLOSED)
        return GC_NEVER;
    if (c->state != GC_RUNNING && c->state != GC_WANT_REPLY)
        return c->deadline;
    return c->pong_due ? 0 : c->sent + GC_PING_AFTER;
}
