// SPDX-License-Identifier: BSD-2-Clause
// TCP over inet (RFC 9293), with window scaling (RFC 7323), retransmission after
// RFC 6298, congestion control after RFC 5681, the checks of RFC 5961 and
// initial sequence numbers after RFC 6528. No timestamps or SACK. It makes no
// calls: segments go out through inet, the time comes in, and what changed is
// reported through `event`, which must not call back in.
#pragma once
#include <inet/inet.h>

#define TCP_MSS 1460u // of IPv4; 20 less over IPv6
#define TCP_GAPS 8    // runs kept that arrived ahead of a hole
#define TCP_TIME_WAITS 64
#define TCP_TIME_WAIT_NS UINT64_C(60000000000)
#define TCP_RTO_MIN_NS UINT64_C(1000000000)
#define TCP_RTO_MAX_NS UINT64_C(60000000000)
#define TCP_RETRIES 8 // retransmissions before a connection is given up
// Of a SYN-ACK: a call not answered is dropped after 7 s, not some minutes,
// since it holds a place in the listener's backlog.
#define TCP_SYN_RETRIES 2
#define TCP_ACK_DELAY_NS UINT64_C(200000000)
#define TCP_KEEPALIVE_NS UINT64_C(30000000000) // services §2.4
#define TCP_KEEPALIVE_PROBES 3                  // unanswered, then the peer is gone

enum tcp_state : uint8_t {
    TCP_CLOSED,
    TCP_LISTEN,
    TCP_SYN_SENT,
    TCP_SYN_RECEIVED,
    TCP_ESTABLISHED,
    TCP_FIN_WAIT_1,
    TCP_FIN_WAIT_2,
    TCP_CLOSE_WAIT,
    TCP_CLOSING,
    TCP_LAST_ACK,
};

enum tcp_error : uint8_t {
    TCP_OK,
    TCP_REFUSED,
    TCP_RESET,
    TCP_TIMED_OUT,
    TCP_UNREACHABLE,
};

struct tcp_range {
    uint32_t from, to; // sequence numbers, `to` excluded
};

struct tcp_conn {
    enum tcp_state state;
    enum tcp_error error;           // why it closed
    struct inet_addr local, remote; // of a listener, local all zero: any of ours
    uint16_t local_port, remote_port;

    // Sending. The buffer holds what is not yet acknowledged, from tx_head.
    uint8_t *tx;
    size_t tx_cap, tx_head, tx_len;
    uint32_t iss, snd_una, snd_nxt, snd_max, snd_wnd, snd_wl1, snd_wl2, wnd_max;
    bool syn_acked, closing; // closing: a FIN follows the data

    // Receiving. The buffer holds what is in order and not yet read, from
    // rx_head; runs ahead of a hole lie further on, where they belong.
    uint8_t *rx;
    size_t rx_cap, rx_head, rx_len;
    uint32_t rcv_nxt, rcv_adv; // rcv_adv: the right edge last offered
    struct tcp_range gap[TCP_GAPS];
    unsigned gaps;
    bool fin_seen, fin_done; // fin_done: everything before the peer's FIN is in
    uint32_t fin_seq;

    uint32_t mss, cwnd, ssthresh, recover;
    uint8_t snd_scale, rcv_scale, duplicates, retries, unacked_segments;
    bool recovering, ack_now, timing, measured;
    uint32_t timed_seq;
    uint64_t timed_at, srtt, rttvar, rto;
    uint64_t retransmit_at, ack_at; // INET_NEVER: not running
    uint64_t challenge_window;      // this connection's own bound (RFC 5961 §7)
    unsigned challenges;
    uint64_t keepalive_ns; // 0: off
    uint64_t keepalive_at; // INET_NEVER: not running
    uint8_t probes;        // sent since the peer was heard

    void *owner; // the caller's
    struct tcp_conn *listener;
    struct tcp_conn *next; // in the stack's list
};

struct tcp_ops {
    // A call for `listener`: a connection with buffers, from tcp_conn_init, or
    // null to drop the call (the backlog is the caller's to count).
    struct tcp_conn *(*accept)(void *ctx, struct tcp_conn *listener);
    // Something of c's changed: its state, what can be read, what can be written.
    void (*event)(void *ctx, struct tcp_conn *c);
    void *ctx;
};

struct tcp_time_wait {
    struct inet_addr local, remote;
    uint32_t snd_nxt, rcv_nxt;
    uint16_t local_port, remote_port;
    uint64_t until; // 0: free
};

struct tcp {
    struct inet *inet;
    struct tcp_ops ops;
    uint8_t secret[32]; // for sequence numbers; random
    struct tcp_conn *conns;
    struct tcp_time_wait wait[TCP_TIME_WAITS];
};

void tcp_init(struct tcp *t, struct inet *inet, const struct tcp_ops *ops,
              const uint8_t secret[32]);
// The buffers stay the connection's until it is released.
void tcp_conn_init(struct tcp_conn *c, uint8_t *tx, size_t tx_cap, uint8_t *rx, size_t rx_cap);
// False: the four numbers are in use, or there is no source address for `remote`
// (inet_source says which).
bool tcp_connect(struct tcp *t, struct tcp_conn *c, uint16_t local_port,
                 const struct inet_addr *remote, uint16_t remote_port, uint64_t now);
// Calls to `local` and port, or to any of our addresses of either family where
// local is null or all zero. False: taken.
bool tcp_listen(struct tcp *t, struct tcp_conn *c, const struct inet_addr *local, uint16_t port);
// Takes what fits. Nothing once closing or closed.
size_t tcp_write(struct tcp *t, struct tcp_conn *c, const void *data, size_t length, uint64_t now);
size_t tcp_read(struct tcp *t, struct tcp_conn *c, void *data, size_t length, uint64_t now);
// The peer's FIN is in and everything before it has been read.
bool tcp_at_end(const struct tcp_conn *c);
size_t tcp_room(const struct tcp_conn *c);
// Sends a FIN. Data still arrives, for as long as the peer sends it: one who
// will not read it releases the connection, after a time of its own.
void tcp_close(struct tcp *t, struct tcp_conn *c, uint64_t now);
// Resets the peer if there is one, and takes c off the stack. c may be reused.
void tcp_release(struct tcp *t, struct tcp_conn *c, uint64_t now);
// The call for `listener` that has waited longest for its handshake to end, for
// a caller whose backlog is full to drop; null if there is none.
struct tcp_conn *tcp_oldest_half_open(const struct tcp *t, const struct tcp_conn *listener);
// Keep-alive (RFC 9293 §3.8.4), off until asked for: after `interval` with
// nothing heard the peer is probed, each interval again, and after
// TCP_KEEPALIVE_PROBES unanswered ones the connection ends TCP_TIMED_OUT.
// interval 0 turns it off. For a connected connection.
void tcp_keepalive(struct tcp *t, struct tcp_conn *c, uint64_t interval, uint64_t now);
// A segment, as delivered for INET_PROTO_TCP.
void tcp_input(struct tcp *t, const struct inet_addr *source, const struct inet_addr *destination,
               const uint8_t *segment, size_t length, uint64_t now);
// An ICMP error about something sent; mtu with INET_UNREACHABLE_SIZE, or 0.
void tcp_unreachable(struct tcp *t, const struct inet_addr *destination, enum inet_unreachable why,
                     uint16_t mtu, const uint8_t *head, size_t length);
void tcp_tick(struct tcp *t, uint64_t now);
uint64_t tcp_deadline(const struct tcp *t);
