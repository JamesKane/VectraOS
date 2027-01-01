// SPDX-License-Identifier: BSD-2-Clause
#include <inet/tcp.h>
#include <inet/udp.h>
#include <rt/string.h>
#include <sha256/sha256.h>

#include "bytes.h"

#define FIN 0x01u
#define SYN 0x02u
#define RST 0x04u
#define PSH 0x08u
#define ACK 0x10u
#define HEADER 20u
#define SYN_OPTIONS 8u
#define CHALLENGES_A_SECOND 10

// Sequence numbers wrap: these compare them within half the circle.
static bool before(uint32_t a, uint32_t b)
{
    return (int32_t)(a - b) < 0;
}

static bool after(uint32_t a, uint32_t b)
{
    return (int32_t)(a - b) > 0;
}

static uint32_t min32(uint32_t a, uint32_t b)
{
    return a < b ? a : b;
}

void tcp_init(struct tcp *t, struct inet *inet, const struct tcp_ops *ops, const uint8_t secret[32])
{
    memset(t, 0, sizeof *t);
    t->inet = inet;
    t->ops = *ops;
    memcpy(t->secret, secret, sizeof t->secret);
}

void tcp_conn_init(struct tcp_conn *c, uint8_t *tx, size_t tx_cap, uint8_t *rx, size_t rx_cap)
{
    memset(c, 0, sizeof *c);
    c->tx = tx;
    c->tx_cap = tx_cap;
    c->rx = rx;
    c->rx_cap = rx_cap;
    c->retransmit_at = c->ack_at = c->keepalive_at = INET_NEVER;
}

static void event(struct tcp *t, struct tcp_conn *c)
{
    t->ops.event(t->ops.ctx, c);
}

static void unlink_conn(struct tcp *t, struct tcp_conn *c)
{
    for (struct tcp_conn **at = &t->conns; *at; at = &(*at)->next) {
        if (*at == c) {
            *at = c->next;
            c->next = nullptr;
            return;
        }
    }
}

// Ends the connection where it stands. What was received can still be read.
static void finish(struct tcp *t, struct tcp_conn *c, enum tcp_error error)
{
    unlink_conn(t, c);
    c->state = TCP_CLOSED;
    c->error = error;
    c->retransmit_at = c->ack_at = c->keepalive_at = INET_NEVER;
    event(t, c);
}

// Puts a segment on the wire.
static void emit(struct tcp *t, const struct inet_addr *local, const struct inet_addr *remote,
                 uint16_t local_port, uint16_t remote_port, uint32_t seq, uint32_t ack,
                 uint8_t flags, uint16_t window, const uint8_t *options, size_t options_length,
                 const uint8_t *data, size_t length, uint64_t now)
{
    uint8_t s[INET_PAYLOAD_MAX];
    size_t header = HEADER + options_length;
    memset(s, 0, header);
    put_be16(s, local_port);
    put_be16(s + 2, remote_port);
    put_be32(s + 4, seq);
    put_be32(s + 8, ack);
    s[12] = (uint8_t)(header / 4 << 4);
    s[13] = flags;
    put_be16(s + 14, window);
    if (options_length)
        memcpy(s + HEADER, options, options_length);
    if (length)
        memcpy(s + header, data, length);
    put_be16(s + 16, inet_transport_checksum(INET_PROTO_TCP, local, remote, s, header + length));
    // What cannot be sent now is sent again when its timer says.
    (void)inet_send(t->inet, INET_PROTO_TCP, local, remote, s, header + length, now);
}

// The largest segment our end of this path takes.
static uint16_t mss_for(const struct inet_addr *remote)
{
    return (uint16_t)(inet_addr_is_v4(remote) ? TCP_MSS : TCP_MSS - 20);
}

static uint32_t receive_window(const struct tcp_conn *c)
{
    size_t room = c->rx_cap - c->rx_len;
    size_t most = (size_t)0xffff << c->rcv_scale;
    return (uint32_t)(room < most ? room : most);
}

// A segment of this connection, `seq` and `flags` as given, carrying `length`
// bytes of the send buffer from `offset`.
static void segment(struct tcp *t, struct tcp_conn *c, uint32_t seq, uint8_t flags, size_t offset,
                    size_t length, uint64_t now)
{
    uint8_t data[TCP_MSS], options[SYN_OPTIONS];
    size_t options_length = 0;
    if (length) {
        size_t at = (c->tx_head + offset) % c->tx_cap;
        size_t first = c->tx_cap - at < length ? c->tx_cap - at : length;
        memcpy(data, c->tx + at, first);
        memcpy(data + first, c->tx, length - first);
    }
    uint32_t window = receive_window(c);
    if (flags & SYN) {
        options[0] = 2, options[1] = 4;
        put_be16(options + 2, mss_for(&c->remote));
        options[4] = 1; // then window scale, aligned
        options[5] = 3, options[6] = 3, options[7] = c->rcv_scale;
        // Scaling is offered in a SYN, and answered only to one who offered it.
        options_length = c->state == TCP_SYN_RECEIVED && !c->snd_scale ? 4 : SYN_OPTIONS;
        window = window > 0xffff ? 0xffff : window;
    }
    uint8_t wire_scale = flags & SYN ? 0 : c->rcv_scale;
    uint16_t field = (uint16_t)(window >> wire_scale);
    if (flags & ACK) {
        c->rcv_adv = c->rcv_nxt + ((uint32_t)field << wire_scale);
        c->ack_now = false;
        c->ack_at = INET_NEVER;
        c->unacked_segments = 0;
    }
    emit(t, &c->local, &c->remote, c->local_port, c->remote_port, seq, flags & ACK ? c->rcv_nxt : 0,
         flags, field, options, options_length, data, length, now);
}

static uint32_t initial_sequence(struct tcp *t, const struct tcp_conn *c, uint64_t now)
{
    uint8_t id[36], digest[32];
    memcpy(id, c->local.b, 16);
    memcpy(id + 16, c->remote.b, 16);
    put_be16(id + 32, c->local_port);
    put_be16(id + 34, c->remote_port);
    struct sha256 hash;
    sha256_init(&hash);
    sha256_update(&hash, t->secret, sizeof t->secret);
    sha256_update(&hash, id, sizeof id);
    sha256_final(&hash, digest);
    return be32(digest) + (uint32_t)(now / 4000); // a 4 us clock
}

static void start_sending(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    c->iss = initial_sequence(t, c, now);
    c->snd_una = c->iss;
    c->snd_nxt = c->snd_max = c->iss + 1;
    c->rto = TCP_RTO_MIN_NS;
    c->mss = 536;
    c->rcv_scale = 0;
    while (c->rcv_scale < 14 && (c->rx_cap >> c->rcv_scale) > 0xffff)
        c->rcv_scale++;
    c->next = t->conns;
    t->conns = c;
}

static struct tcp_conn *find(struct tcp *t, const struct inet_addr *local, uint16_t local_port,
                             const struct inet_addr *remote, uint16_t remote_port)
{
    for (struct tcp_conn *c = t->conns; c; c = c->next) {
        if (c->state != TCP_LISTEN && c->local_port == local_port &&
            c->remote_port == remote_port && inet_addr_eq(&c->remote, remote) &&
            inet_addr_eq(&c->local, local))
            return c;
    }
    return nullptr;
}

// One on the address itself before one on any.
static struct tcp_conn *listener_on(struct tcp *t, const struct inet_addr *local, uint16_t port)
{
    struct tcp_conn *any = nullptr;
    for (struct tcp_conn *c = t->conns; c; c = c->next) {
        if (c->state != TCP_LISTEN || c->local_port != port)
            continue;
        if (inet_addr_eq(&c->local, local))
            return c;
        if (inet_addr_any(&c->local))
            any = c;
    }
    return any;
}

bool tcp_connect(struct tcp *t, struct tcp_conn *c, uint16_t local_port,
                 const struct inet_addr *remote, uint16_t remote_port, uint64_t now)
{
    struct inet_addr local;
    if (inet_source(t->inet, remote, &local) || find(t, &local, local_port, remote, remote_port))
        return false;
    for (unsigned i = 0; i < TCP_TIME_WAITS; i++) {
        const struct tcp_time_wait *w = &t->wait[i];
        if (w->until > now && w->local_port == local_port && w->remote_port == remote_port &&
            inet_addr_eq(&w->remote, remote) && inet_addr_eq(&w->local, &local))
            return false;
    }
    c->local = local;
    c->remote = *remote;
    c->local_port = local_port;
    c->remote_port = remote_port;
    c->state = TCP_SYN_SENT;
    start_sending(t, c, now);
    c->retransmit_at = now + c->rto;
    segment(t, c, c->iss, SYN, 0, 0, now);
    return true;
}

bool tcp_listen(struct tcp *t, struct tcp_conn *c, const struct inet_addr *local, uint16_t port)
{
    static const struct inet_addr any;
    if (!local)
        local = &any;
    // "0.0.0.0" and "::" are any, too.
    const struct inet_addr zero4 = inet_v4(0);
    if (inet_addr_eq(local, &zero4))
        local = &any;
    for (const struct tcp_conn *k = t->conns; k; k = k->next) {
        if (k->state == TCP_LISTEN && k->local_port == port &&
            (inet_addr_any(local) || inet_addr_any(&k->local) || inet_addr_eq(&k->local, local)))
            return false;
    }
    c->local = *local;
    c->state = TCP_LISTEN;
    c->local_port = port;
    c->next = t->conns;
    t->conns = c;
    return true;
}

// Sends what the windows allow, and an acknowledgement if one is owed.
// Closed with nothing left to send but the FIN, which is not yet acknowledged.
static bool fin_alone(const struct tcp_conn *c)
{
    return !c->tx_len && (c->state == TCP_FIN_WAIT_1 || c->state == TCP_LAST_ACK);
}

static void output(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    if (c->state == TCP_CLOSED || c->state == TCP_LISTEN || c->state == TCP_SYN_SENT ||
        c->state == TCP_SYN_RECEIVED)
        return;
    bool sent = false;
    for (;;) {
        uint32_t flight = c->snd_nxt - c->snd_una;
        uint32_t window = min32(c->snd_wnd, c->cwnd);
        if (flight >= window)
            break;
        // Sequence space used by data; the FIN is one past the last byte.
        uint32_t offset = flight;
        if (offset > c->tx_len)
            break; // the FIN is out
        uint32_t left = (uint32_t)c->tx_len - offset;
        uint32_t length = min32(min32(left, c->mss), window - flight);
        bool fin = c->closing && offset + length == c->tx_len;
        if (!length && !fin)
            break;
        // A short segment waits while data is unacknowledged, unless it ends
        // what there is.
        if (length < c->mss && length < left && flight)
            break;
        uint8_t flags = ACK;
        if (length && offset + length == c->tx_len)
            flags |= PSH;
        if (fin)
            flags |= FIN;
        uint32_t seq = c->snd_nxt;
        segment(t, c, seq, flags, offset, length, now);
        sent = true;
        c->snd_nxt += length + (fin ? 1 : 0);
        if (after(c->snd_nxt, c->snd_max)) {
            // Only what is sent for the first time is timed (Karn).
            if (!c->timing) {
                c->timing = true;
                c->timed_seq = seq;
                c->timed_at = now;
            }
            c->snd_max = c->snd_nxt;
        }
        if (c->retransmit_at == INET_NEVER)
            c->retransmit_at = now + c->rto;
    }
    // A shut window with data or a FIN waiting: the timer probes it.
    if (c->retransmit_at == INET_NEVER && (c->tx_len || fin_alone(c)) && !c->snd_wnd)
        c->retransmit_at = now + c->rto;
    // The highest sent, not snd_nxt: see above.
    if (!sent && c->ack_now)
        segment(t, c, c->snd_max, ACK, 0, 0, now);
}

size_t tcp_room(const struct tcp_conn *c)
{
    bool open = !c->closing && (c->state == TCP_ESTABLISHED || c->state == TCP_CLOSE_WAIT ||
                                c->state == TCP_SYN_SENT || c->state == TCP_SYN_RECEIVED);
    return open ? c->tx_cap - c->tx_len : 0;
}

size_t tcp_write(struct tcp *t, struct tcp_conn *c, const void *data, size_t length, uint64_t now)
{
    size_t room = tcp_room(c);
    if (length > room)
        length = room;
    if (length) {
        size_t at = (c->tx_head + c->tx_len) % c->tx_cap;
        size_t first = c->tx_cap - at < length ? c->tx_cap - at : length;
        memcpy(c->tx + at, data, first);
        memcpy(c->tx, (const uint8_t *)data + first, length - first);
        c->tx_len += length;
        output(t, c, now);
    }
    return length;
}

size_t tcp_read(struct tcp *t, struct tcp_conn *c, void *data, size_t length, uint64_t now)
{
    if (length > c->rx_len)
        length = c->rx_len;
    if (!length)
        return 0;
    size_t first = c->rx_cap - c->rx_head < length ? c->rx_cap - c->rx_head : length;
    memcpy(data, c->rx + c->rx_head, first);
    memcpy((uint8_t *)data + first, c->rx, length - first);
    c->rx_head = (c->rx_head + length) % c->rx_cap;
    c->rx_len -= length;
    // Tell the peer once the window it knows of has grown enough to matter.
    if (c->state == TCP_ESTABLISHED || c->state == TCP_FIN_WAIT_1 || c->state == TCP_FIN_WAIT_2) {
        uint32_t offered = c->rcv_adv - c->rcv_nxt, now_open = receive_window(c);
        if (now_open >= offered + 2 * TCP_MSS || now_open >= offered + c->rx_cap / 2) {
            c->ack_now = true;
            output(t, c, now);
        }
    }
    return length;
}

bool tcp_at_end(const struct tcp_conn *c)
{
    return c->fin_done && !c->rx_len;
}

void tcp_close(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    switch (c->state) {
    case TCP_LISTEN:
    case TCP_SYN_SENT:
        finish(t, c, TCP_OK);
        return;
    case TCP_SYN_RECEIVED:
    case TCP_ESTABLISHED:
        c->state = TCP_FIN_WAIT_1;
        break;
    case TCP_CLOSE_WAIT:
        c->state = TCP_LAST_ACK;
        break;
    default:
        return;
    }
    c->closing = true;
    output(t, c, now);
}

void tcp_release(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    if (c->state == TCP_LISTEN) {
        // Calls not yet established go with their listener.
        for (struct tcp_conn *child = t->conns, *next; child; child = next) {
            next = child->next;
            if (child->listener == c && child->state == TCP_SYN_RECEIVED)
                finish(t, child, TCP_RESET);
        }
        for (struct tcp_conn *child = t->conns; child; child = child->next) {
            if (child->listener == c)
                child->listener = nullptr;
        }
    } else if (c->state != TCP_CLOSED && c->state != TCP_SYN_SENT) {
        segment(t, c, c->snd_max, RST | ACK, 0, 0, now);
    }
    unlink_conn(t, c);
    c->state = TCP_CLOSED;
    c->retransmit_at = c->ack_at = c->keepalive_at = INET_NEVER;
}

struct tcp_conn *tcp_oldest_half_open(const struct tcp *t, const struct tcp_conn *listener)
{
    struct tcp_conn *oldest = nullptr;
    for (struct tcp_conn *c = t->conns; c; c = c->next) { // the newest first
        if (c->listener == listener && c->state == TCP_SYN_RECEIVED)
            oldest = c;
    }
    return oldest;
}

static void wait_out(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    struct tcp_time_wait *slot = &t->wait[0];
    for (unsigned i = 0; i < TCP_TIME_WAITS; i++) {
        if (t->wait[i].until < slot->until)
            slot = &t->wait[i]; // a free one, or the nearest to its end
    }
    *slot = (struct tcp_time_wait){.local = c->local,
                                   .remote = c->remote,
                                   .local_port = c->local_port,
                                   .remote_port = c->remote_port,
                                   .snd_nxt = c->snd_max,
                                   .rcv_nxt = c->rcv_nxt,
                                   .until = now + TCP_TIME_WAIT_NS};
    finish(t, c, TCP_OK);
}

// A reset in answer to a segment that belongs to nothing (RFC 9293 §3.10.7.1).
static void refuse(struct tcp *t, const struct inet_addr *source,
                   const struct inet_addr *destination, const uint8_t *s, size_t data, uint64_t now)
{
    uint8_t flags = s[13];
    if (flags & RST)
        return;
    uint32_t seq = be32(s + 4), ack = be32(s + 8);
    uint16_t from = be16(s), to = be16(s + 2);
    if (flags & ACK)
        emit(t, destination, source, to, from, ack, 0, RST, 0, nullptr, 0, nullptr, 0, now);
    else
        emit(t, destination, source, to, from, 0,
             seq + (uint32_t)data + (flags & SYN ? 1 : 0) + (flags & FIN ? 1 : 0), RST | ACK, 0,
             nullptr, 0, nullptr, 0, now);
}

// An acknowledgement asked for by a segment that is not believed (RFC 5961),
// no more than a few a second on each connection. A bound shared by all would
// tell one who can see their own challenges what others were sent (CVE-2016-5696).
static void challenge(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    if (now - c->challenge_window >= 1000000000u) {
        c->challenge_window = now;
        c->challenges = 0;
    }
    if (c->challenges++ < CHALLENGES_A_SECOND)
        segment(t, c, c->snd_max, ACK, 0, 0, now);
}

static void options(struct tcp_conn *c, const uint8_t *o, size_t length)
{
    bool scaled = false;
    c->mss = 536;
    for (size_t i = 0; i < length && o[i];) {
        if (o[i] == 1) {
            i++;
            continue;
        }
        if (length - i < 2 || o[i + 1] < 2 || o[i + 1] > length - i)
            break;
        if (o[i] == 2 && o[i + 1] == 4 && be16(o + i + 2) >= 64)
            c->mss = min32(be16(o + i + 2), mss_for(&c->remote));
        if (o[i] == 3 && o[i + 1] == 3) {
            c->snd_scale = o[i + 2] > 14 ? 14 : o[i + 2];
            // Zero is a valid shift, but says the same as none to us.
            scaled = c->snd_scale > 0;
        }
        i += o[i + 1];
    }
    if (!scaled)
        c->snd_scale = 0, c->rcv_scale = 0;
}

static void established(struct tcp *t, struct tcp_conn *c)
{
    c->state = c->closing ? TCP_FIN_WAIT_1 : TCP_ESTABLISHED;
    c->syn_acked = true;
    c->cwnd = 10 * c->mss; // RFC 6928
    c->ssthresh = UINT32_MAX / 2;
    c->retries = 0;
    c->retransmit_at = INET_NEVER;
    event(t, c);
}

static void measure(struct tcp_conn *c, uint64_t now)
{
    uint64_t r = now - c->timed_at;
    if (!c->measured) {
        c->srtt = r;
        c->rttvar = r / 2;
        c->measured = true;
    } else {
        uint64_t d = c->srtt > r ? c->srtt - r : r - c->srtt;
        c->rttvar = (3 * c->rttvar + d) / 4;
        c->srtt = (7 * c->srtt + r) / 8;
    }
    c->rto = c->srtt + 4 * c->rttvar;
    if (c->rto < TCP_RTO_MIN_NS)
        c->rto = TCP_RTO_MIN_NS;
    if (c->rto > TCP_RTO_MAX_NS)
        c->rto = TCP_RTO_MAX_NS;
    c->timing = false;
}

// New data is acknowledged, up to `ack`.
static void acknowledged(struct tcp *t, struct tcp_conn *c, uint32_t ack, uint64_t now)
{
    uint32_t n = ack - c->snd_una;
    uint32_t data = min32(n, (uint32_t)c->tx_len); // the rest is the FIN
    c->tx_head = (c->tx_head + data) % c->tx_cap;
    c->tx_len -= data;
    c->snd_una = ack;
    if (before(c->snd_nxt, ack))
        c->snd_nxt = ack;
    if (c->timing && after(ack, c->timed_seq))
        measure(c, now);
    c->retries = 0;
    if (c->recovering && !before(ack, c->recover)) {
        c->recovering = false;
        c->cwnd = c->ssthresh;
    } else if (c->recovering) { // a partial one: the next hole (RFC 6582)
        uint32_t length = min32((uint32_t)c->tx_len, c->mss);
        if (length)
            segment(t, c, c->snd_una, ACK, 0, length, now);
    } else if (c->cwnd < c->ssthresh) {
        c->cwnd += min32(n, c->mss);
    } else {
        uint32_t step = c->mss * c->mss / c->cwnd;
        c->cwnd += step ? step : 1;
    }
    if (c->cwnd > c->tx_cap + c->mss)
        c->cwnd = (uint32_t)c->tx_cap + c->mss;
    c->duplicates = 0;
    c->retransmit_at = c->snd_una == c->snd_max ? INET_NEVER : now + c->rto;
    event(t, c);
}

static void retransmit_first(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    uint32_t length = min32((uint32_t)c->tx_len, c->mss);
    bool fin = c->closing && length == c->tx_len && after(c->snd_max, c->snd_una + length);
    c->timing = false;
    if (length || fin)
        segment(t, c, c->snd_una, (uint8_t)(ACK | (fin ? FIN : 0)), 0, length, now);
}

// Joins [from, to) to the runs ahead of the hole. False: there is no room to
// remember it, and it is dropped.
static bool remember(struct tcp_conn *c, uint32_t from, uint32_t to)
{
    unsigned kept = 0;
    for (unsigned i = 0; i < c->gaps; i++) {
        struct tcp_range r = c->gap[i];
        if (after(r.from, to) || before(r.to, from)) {
            c->gap[kept++] = r;
            continue;
        }
        if (before(r.from, from))
            from = r.from;
        if (after(r.to, to))
            to = r.to;
    }
    c->gaps = kept;
    if (kept == TCP_GAPS)
        return false;
    c->gap[c->gaps++] = (struct tcp_range){from, to};
    return true;
}

// Puts received bytes where they belong, inside the window.
static void receive(struct tcp *t, struct tcp_conn *c, uint32_t seq, const uint8_t *data,
                    size_t length)
{
    if (before(seq, c->rcv_nxt)) {
        uint32_t old = c->rcv_nxt - seq;
        if (old >= length)
            return;
        data += old;
        length -= old;
        seq = c->rcv_nxt;
    }
    size_t offset = seq - c->rcv_nxt, room = c->rx_cap - c->rx_len;
    if (offset >= room)
        return;
    if (length > room - offset)
        length = room - offset;
    size_t at = (c->rx_head + c->rx_len + offset) % c->rx_cap;
    size_t first = c->rx_cap - at < length ? c->rx_cap - at : length;
    memcpy(c->rx + at, data, first);
    memcpy(c->rx, data + first, length - first);
    if (offset) {
        (void)remember(c, seq, seq + (uint32_t)length);
        c->ack_now = true;
        return;
    }
    uint32_t end = seq + (uint32_t)length;
    bool filled = false;
    for (unsigned i = 0; i < c->gaps;) {
        if (!after(c->gap[i].from, end)) {
            if (after(c->gap[i].to, end))
                end = c->gap[i].to;
            c->gap[i] = c->gap[--c->gaps];
            filled = true;
            i = 0; // the new end may reach another
        } else {
            i++;
        }
    }
    c->rx_len += end - c->rcv_nxt;
    c->rcv_nxt = end;
    if (filled || ++c->unacked_segments >= 2)
        c->ack_now = true;
    event(t, c);
}

void tcp_input(struct tcp *t, const struct inet_addr *source, const struct inet_addr *destination,
               const uint8_t *s, size_t length, uint64_t now)
{
    // No call is taken to, or from, a group or everyone.
    if (length < HEADER || !inet_is_ours(t->inet, destination) || inet_addr_multicast(source))
        return;
    size_t header = (size_t)(s[12] >> 4) * 4;
    if (header < HEADER || header > length ||
        inet_transport_checksum(INET_PROTO_TCP, source, destination, s, length) != 0)
        return;
    uint16_t from = be16(s), to = be16(s + 2);
    uint32_t seq = be32(s + 4), ack = be32(s + 8);
    uint8_t flags = s[13];
    const uint8_t *data = s + header;
    size_t n = length - header;

    struct tcp_conn *c = find(t, destination, to, source, from);
    if (!c) {
        for (unsigned i = 0; i < TCP_TIME_WAITS; i++) {
            struct tcp_time_wait *w = &t->wait[i];
            if (w->until <= now || w->local_port != to || w->remote_port != from ||
                !inet_addr_eq(&w->remote, source) || !inet_addr_eq(&w->local, destination))
                continue;
            if (flags & RST) {
                if (seq == w->rcv_nxt)
                    w->until = 0;
                return;
            }
            if (flags & SYN && after(seq, w->rcv_nxt)) {
                w->until = 0; // a new one may take its place
                break;
            }
            if (n || flags & FIN) // the peer did not hear our last ACK
                emit(t, destination, source, to, from, w->snd_nxt, w->rcv_nxt, ACK, 0xffff, nullptr,
                     0, nullptr, 0, now);
            return;
        }
        struct tcp_conn *listener = listener_on(t, destination, to);
        if (!listener || flags & (RST | ACK) || !(flags & SYN)) {
            if (!listener || flags & ACK)
                refuse(t, source, destination, s, n, now);
            return;
        }
        c = t->ops.accept(t->ops.ctx, listener);
        if (!c)
            return;
        c->local = *destination;
        c->remote = *source;
        c->local_port = to;
        c->remote_port = from;
        c->listener = listener;
        c->state = TCP_SYN_RECEIVED;
        start_sending(t, c, now);
        options(c, s + HEADER, header - HEADER);
        c->rcv_nxt = seq + 1;
        c->snd_wnd = c->wnd_max = be16(s + 14);
        c->snd_wl1 = seq;
        c->snd_wl2 = c->iss;
        c->retransmit_at = now + c->rto;
        segment(t, c, c->iss, SYN | ACK, 0, 0, now);
        return;
    }

    if (c->state == TCP_SYN_SENT) {
        if (flags & ACK && ack != c->iss + 1) {
            refuse(t, source, destination, s, n, now);
            return;
        }
        if (flags & RST) {
            if (flags & ACK)
                finish(t, c, TCP_REFUSED);
            return;
        }
        // A simultaneous open is not answered: the peer's SYN is dropped, and
        // ours is refused or accepted in its turn.
        if (!(flags & SYN) || !(flags & ACK))
            return;
        options(c, s + HEADER, header - HEADER);
        c->rcv_nxt = seq + 1;
        c->snd_una = ack;
        c->snd_wnd = c->wnd_max = be16(s + 14);
        c->snd_wl1 = seq;
        c->snd_wl2 = ack;
        established(t, c);
        c->ack_now = true;
        output(t, c, now);
        return;
    }

    // Is any of it in the window? (RFC 9293 §3.10.7.4)
    uint32_t window = receive_window(c);
    uint32_t span = (uint32_t)n + (flags & SYN ? 1 : 0) + (flags & FIN ? 1 : 0);
    uint32_t edge = c->rcv_nxt + window;
    bool acceptable =
        !span ? (window ? !before(seq, c->rcv_nxt) && before(seq, edge) : seq == c->rcv_nxt)
              : window && before(seq, edge) && after(seq + span, c->rcv_nxt);
    if (flags & RST) {
        if (seq == c->rcv_nxt)
            finish(t, c, c->state == TCP_SYN_RECEIVED ? TCP_REFUSED : TCP_RESET);
        else if (!before(seq, c->rcv_nxt) && before(seq, edge))
            challenge(t, c, now);
        return;
    }
    if (flags & SYN) {
        if (c->state == TCP_SYN_RECEIVED && seq + 1 == c->rcv_nxt)
            segment(t, c, c->iss, SYN | ACK, 0, 0, now); // ours was lost
        else
            challenge(t, c, now);
        return;
    }
    // The peer is there, whatever it says: one answering a probe of ours may be
    // past what our shut window takes.
    if (c->keepalive_ns) {
        c->probes = 0;
        c->keepalive_at = now + c->keepalive_ns;
    }
    if (!acceptable) {
        // An old or early segment, or a probe of a shut window: say where we are.
        if (window || seq != c->rcv_nxt) {
            segment(t, c, c->snd_max, ACK, 0, 0, now);
            return;
        }
        c->ack_now = c->ack_now || n || flags & FIN;
    }
    if (!(flags & ACK))
        return;

    if (c->state == TCP_SYN_RECEIVED) {
        if (ack != c->iss + 1) {
            refuse(t, source, destination, s, n, now);
            return;
        }
        c->snd_una = ack;
        c->snd_wnd = (uint32_t)be16(s + 14) << c->snd_scale;
        c->wnd_max = c->snd_wnd;
        c->snd_wl1 = seq;
        c->snd_wl2 = ack;
        established(t, c);
    } else {
        if (after(ack, c->snd_max) || before(ack, c->snd_una - c->wnd_max)) {
            challenge(t, c, now);
            return;
        }
        uint32_t offered = (uint32_t)be16(s + 14) << c->snd_scale;
        if (!offered)
            c->retries = 0;
        if (after(ack, c->snd_una)) {
            acknowledged(t, c, ack, now);
        } else if (ack == c->snd_una && !n && !(flags & FIN) && offered == c->snd_wnd &&
                   c->snd_max != c->snd_una) {
            if (++c->duplicates == 3 && !c->recovering) {
                uint32_t flight = c->snd_nxt - c->snd_una;
                c->ssthresh = flight / 2 > 2 * c->mss ? flight / 2 : 2 * c->mss;
                c->recover = c->snd_max;
                c->recovering = true;
                retransmit_first(t, c, now);
                c->cwnd = c->ssthresh + 3 * c->mss;
            } else if (c->recovering) {
                c->cwnd += c->mss;
            }
        }
        if (!before(ack, c->snd_una) &&
            (before(c->snd_wl1, seq) || (c->snd_wl1 == seq && !after(c->snd_wl2, ack)))) {
            if (!c->snd_wnd && offered) {
                c->retries = 0;
                c->retransmit_at = c->snd_max == c->snd_una ? INET_NEVER : now + c->rto;
            }
            c->snd_wnd = offered;
            if (offered > c->wnd_max)
                c->wnd_max = offered;
            c->snd_wl1 = seq;
            c->snd_wl2 = ack;
        }
    }

    // Our FIN is acknowledged when everything we sent is.
    bool fin_acked = c->closing && !c->tx_len && c->snd_una == c->snd_max &&
                     c->snd_max != c->iss + 1 && after(c->snd_max, c->iss + 1);
    if (fin_acked && c->state == TCP_FIN_WAIT_1) {
        c->state = TCP_FIN_WAIT_2;
        event(t, c);
    }

    if (n &&
        (c->state == TCP_ESTABLISHED || c->state == TCP_FIN_WAIT_1 || c->state == TCP_FIN_WAIT_2))
        receive(t, c, seq, data, n);
    if (flags & FIN && !c->fin_seen) {
        c->fin_seen = true;
        c->fin_seq = seq + (uint32_t)n;
    }
    if (c->fin_seen && !c->fin_done && c->rcv_nxt == c->fin_seq) {
        c->fin_done = true;
        c->rcv_nxt++;
        c->ack_now = true;
        if (c->state == TCP_ESTABLISHED)
            c->state = TCP_CLOSE_WAIT;
        else if (c->state == TCP_FIN_WAIT_1)
            c->state = TCP_CLOSING;
        event(t, c);
    } else if (flags & FIN) {
        c->ack_now = true;
    }

    if (c->fin_done && c->state == TCP_FIN_WAIT_2) {
        segment(t, c, c->snd_max, ACK, 0, 0, now);
        wait_out(t, c, now);
        return;
    }
    if (fin_acked && c->state == TCP_CLOSING) {
        if (c->ack_now)
            segment(t, c, c->snd_max, ACK, 0, 0, now);
        wait_out(t, c, now);
        return;
    }
    if (fin_acked && c->state == TCP_LAST_ACK) {
        finish(t, c, TCP_OK);
        return;
    }
    output(t, c, now);
    if (c->unacked_segments && c->ack_at == INET_NEVER)
        c->ack_at = now + TCP_ACK_DELAY_NS;
}

void tcp_unreachable(struct tcp *t, const struct inet_addr *destination, enum inet_unreachable why,
                     uint16_t mtu, const uint8_t *head, size_t length)
{
    if (length < 8)
        return;
    struct tcp_conn *c = nullptr;
    for (struct tcp_conn *k = t->conns; k && !c; k = k->next) {
        if (k->state != TCP_LISTEN && k->local_port == be16(head) &&
            k->remote_port == be16(head + 2) && inet_addr_eq(&k->remote, destination))
            c = k;
    }
    if (!c)
        return;
    uint32_t seq = be32(head + 4);
    if (before(seq, c->snd_una) || after(seq, c->snd_max))
        return; // not about anything outstanding (RFC 5927)
    if (why == INET_UNREACHABLE_SIZE) {
        // What the path takes, less the headers; in IPv4, where none may be
        // said, what every path takes.
        uint32_t most = inet_addr_is_v4(destination) ? 536 : (mtu ? mtu - 60u : 1220);
        if (c->mss > most)
            c->mss = most;
        return;
    }
    // While connecting it ends the attempt; later it may pass.
    if (c->state == TCP_SYN_SENT)
        finish(t, c, TCP_UNREACHABLE);
}

static void expire(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    bool probing = !c->snd_wnd && c->state != TCP_SYN_SENT && c->state != TCP_SYN_RECEIVED;
    // A shut window is probed for as long as the peer answers.
    unsigned most = c->state == TCP_SYN_RECEIVED ? TCP_SYN_RETRIES : TCP_RETRIES;
    if (++c->retries > most && !probing) {
        finish(t, c, TCP_TIMED_OUT);
        return;
    }
    c->rto = c->rto * 2 > TCP_RTO_MAX_NS ? TCP_RTO_MAX_NS : c->rto * 2;
    c->retransmit_at = now + c->rto;
    c->timing = false;
    if (c->state == TCP_SYN_SENT) {
        segment(t, c, c->iss, SYN, 0, 0, now);
    } else if (c->state == TCP_SYN_RECEIVED) {
        segment(t, c, c->iss, SYN | ACK, 0, 0, now);
    } else if (probing) {
        if (c->retries > 60) {
            finish(t, c, TCP_TIMED_OUT);
            return;
        }
        if (c->tx_len) {
            segment(t, c, c->snd_una, ACK, 0, 1, now);
            if (after(c->snd_una + 1, c->snd_max))
                c->snd_max = c->snd_nxt = c->snd_una + 1;
        } else if (fin_alone(c)) {
            segment(t, c, c->snd_una, ACK | FIN, 0, 0, now);
            c->snd_max = c->snd_nxt = c->snd_una + 1;
        }
    } else {
        uint32_t flight = c->snd_max - c->snd_una;
        c->ssthresh = flight / 2 > 2 * c->mss ? flight / 2 : 2 * c->mss;
        c->cwnd = c->mss;
        c->recovering = false;
        c->duplicates = 0;
        c->snd_nxt = c->snd_una;
        output(t, c, now);
    }
}

void tcp_keepalive(struct tcp *t, struct tcp_conn *c, uint64_t interval, uint64_t now)
{
    (void)t;
    c->keepalive_ns = interval;
    c->probes = 0;
    c->keepalive_at = interval && c->state != TCP_CLOSED ? now + interval : INET_NEVER;
}

// The peer has been quiet for an interval.
static void keepalive(struct tcp *t, struct tcp_conn *c, uint64_t now)
{
    c->keepalive_at = now + c->keepalive_ns;
    // A window the peer shut is probed for as long as it answers, which by
    // backoff is about an hour of silence: asked here too.
    bool shut =
        c->tx_len && !c->snd_wnd && c->state != TCP_SYN_SENT && c->state != TCP_SYN_RECEIVED;
    // Otherwise with something of ours unacknowledged the retransmission timer
    // asks. The states that send a FIN are all of that kind.
    bool idle =
        (c->state == TCP_ESTABLISHED || c->state == TCP_CLOSE_WAIT || c->state == TCP_FIN_WAIT_2) &&
        !c->tx_len && c->snd_una == c->snd_max;
    if (!shut && !idle) {
        c->probes = 0;
        return;
    }
    if (c->probes == TCP_KEEPALIVE_PROBES) {
        finish(t, c, TCP_TIMED_OUT);
        return;
    }
    c->probes++;
    // One behind what the peer expects: it answers with where it is.
    segment(t, c, c->snd_una - 1, ACK, 0, 0, now);
}

void tcp_tick(struct tcp *t, uint64_t now)
{
    for (struct tcp_conn *c = t->conns, *next; c; c = next) {
        next = c->next;
        if (now >= c->ack_at) {
            c->ack_at = INET_NEVER;
            segment(t, c, c->snd_max, ACK, 0, 0, now);
        }
        if (now >= c->retransmit_at) {
            c->retransmit_at = INET_NEVER;
            expire(t, c, now);
        }
        if (c->state != TCP_CLOSED && now >= c->keepalive_at)
            keepalive(t, c, now);
    }
}

uint64_t tcp_deadline(const struct tcp *t)
{
    uint64_t next = INET_NEVER;
    for (const struct tcp_conn *c = t->conns; c; c = c->next) {
        if (c->retransmit_at < next)
            next = c->retransmit_at;
        if (c->ack_at < next)
            next = c->ack_at;
        if (c->keepalive_at < next)
            next = c->keepalive_at;
    }
    return next;
}
