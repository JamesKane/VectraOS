// SPDX-License-Identifier: BSD-2-Clause
#include <inet/tcp.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "v6peer.h"
#include "vx.h"

enum { BUFFER = 65536 };

static struct inet stack;
static struct tcp tcp;
static struct tcp_conn conn;
static int wire = -1;
static struct sockaddr_in qemu;

static uint64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}

static void send_frame(void *ctx, const uint8_t *frame, size_t length)
{
    (void)ctx;
    (void)sendto(wire, frame, length, 0, (struct sockaddr *)&qemu, sizeof qemu);
}

static void deliver(void *ctx, uint8_t protocol, const struct inet_addr *source,
                    const struct inet_addr *destination, const uint8_t *payload, size_t length)
{
    (void)ctx;
    if (protocol == INET_PROTO_TCP)
        tcp_input(&tcp, source, destination, payload, length, now());
}

static void failed(void *ctx, uint8_t protocol, const struct inet_addr *destination,
                   enum inet_unreachable why, uint16_t mtu, const uint8_t *head, size_t length)
{
    (void)ctx;
    if (protocol == INET_PROTO_TCP)
        tcp_unreachable(&tcp, destination, why, mtu, head, length);
}

static struct tcp_conn *no_calls(void *ctx, struct tcp_conn *listener)
{
    (void)ctx;
    (void)listener;
    return nullptr;
}

static void nothing(void *ctx, struct tcp_conn *c)
{
    (void)ctx;
    (void)c;
}

static const uint8_t guest_mac[INET_MAC] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};

// fe80:: and the EUI-64 of it.
static const struct inet_addr guest = {
    {0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0x50, 0x54, 0x00, 0xff, 0xfe, 0x12, 0x34, 0x56}};

static void relay(int listener, uint16_t guest_port)
{
    static const uint8_t mac[INET_MAC] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x99};
    static uint8_t tx[BUFFER], rx[BUFFER], data[BUFFER], held[BUFFER];
    inet_init(&stack, mac,
              &(struct inet_ops){.send = send_frame, .deliver = deliver, .failed = failed});
    uint8_t secret[32];
    arc4random_buf(secret, sizeof secret);
    tcp_init(&tcp, &stack, &(struct tcp_ops){.accept = no_calls, .event = nothing}, secret);
    inet6_up(&stack, now());
    int client = -1;
    bool connected = false, sent_fin = false;
    size_t held_at = 0, held_n = 0; // read from the client, not yet taken by TCP
    uint16_t local_port = 40000;
    pid_t parent = getppid();
    while (getppid() == parent) {
        bool want = client >= 0 && connected && !sent_fin && held_n == held_at;
        struct pollfd p[3] = {{.fd = wire, .events = POLLIN},
                              {.fd = client < 0 ? listener : -1, .events = POLLIN},
                              {.fd = want ? client : -1, .events = POLLIN}};
        if (poll(p, 3, 20) < 0)
            continue;
        if (p[0].revents & POLLIN) {
            ssize_t n = recv(wire, data, sizeof data, 0);
            // The guest's frames alone: the hub gives us the user network's too,
            // which routes nothing of the link and says so of what we send.
            if (n > 14 && !memcmp(data + 6, guest_mac, INET_MAC))
                inet_input(&stack, data, (size_t)n, now());
        }
        if (p[1].revents & POLLIN) {
            client = accept(listener, nullptr, nullptr);
            connected = sent_fin = false;
            held_at = held_n = 0;
        }
        // Until our own address has been checked there is no source for it.
        if (client >= 0 && !connected) {
            tcp_conn_init(&conn, tx, sizeof tx, rx, sizeof rx);
            connected = tcp_connect(&tcp, &conn, local_port, &guest, guest_port, now());
            local_port += connected;
        }
        if (p[2].revents) {
            ssize_t n = read(client, held, sizeof held);
            if (n > 0) {
                held_at = 0;
                held_n = (size_t)n;
            } else {
                tcp_close(&tcp, &conn, now());
                sent_fin = true;
            }
        }
        if (client >= 0 && connected) {
            if (held_at < held_n)
                held_at += tcp_write(&tcp, &conn, held + held_at, held_n - held_at, now());
            size_t n;
            while ((n = tcp_read(&tcp, &conn, data, sizeof data, now())) > 0) {
                if (write(client, data, n) != (ssize_t)n)
                    break;
            }
            if (tcp_at_end(&conn) || conn.state == TCP_CLOSED) {
                tcp_release(&tcp, &conn, now());
                close(client);
                client = -1;
            }
        }
        inet_tick(&stack, now());
        tcp_tick(&tcp, now());
    }
}

// A socket on 127.0.0.1 and the port it got.
static int bound(int type, uint16_t *port)
{
    int s = socket(AF_INET, type, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof a;
    if (s < 0 || bind(s, (struct sockaddr *)&a, size) ||
        getsockname(s, (struct sockaddr *)&a, &size))
        die("no port for the IPv6 host");
    *port = ntohs(a.sin_port);
    return s;
}

struct v6peer v6peer_start(uint16_t guest_port)
{
    struct v6peer peer = {};
    wire = bound(SOCK_DGRAM, &peer.ours);
    close(bound(SOCK_DGRAM, &peer.qemu)); // one QEMU can then take
    int listener = bound(SOCK_STREAM, &peer.port);
    if (listen(listener, 4))
        die("the IPv6 host cannot listen");
    qemu = (struct sockaddr_in){.sin_family = AF_INET,
                                .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
                                .sin_port = htons(peer.qemu)};
    fflush(nullptr);
    pid_t pid = fork();
    if (pid < 0)
        die("cannot fork");
    if (!pid) {
        signal(SIGPIPE, SIG_IGN);
        relay(listener, guest_port);
        _exit(0);
    }
    peer.pid = pid;
    close(listener);
    close(wire);
    return peer;
}

void v6peer_stop(struct v6peer *p)
{
    if (!p->pid)
        return;
    kill(p->pid, SIGTERM);
    waitpid(p->pid, nullptr, 0);
    p->pid = 0;
}
