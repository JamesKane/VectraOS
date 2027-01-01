// SPDX-License-Identifier: BSD-2-Clause
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include "netpeer.h"
#include "vx.h"

enum { CONNECTIONS = 8, SOCKETS = 3 + CONNECTIONS };

// A socket on the loopback of `family`, on *port or a free one, which is said.
static int bound(int family, int type, uint16_t *port)
{
    int s = socket(family, type, 0);
    struct sockaddr_in four = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(*port)};
    struct sockaddr_in6 six = {
        .sin6_family = AF_INET6, .sin6_addr = IN6ADDR_LOOPBACK_INIT, .sin6_port = htons(*port)};
    struct sockaddr *a = family == AF_INET ? (struct sockaddr *)&four : (struct sockaddr *)&six;
    socklen_t size = family == AF_INET ? sizeof four : sizeof six;
    if (s < 0 || bind(s, a, size) || getsockname(s, a, &size))
        return -1;
    *port = ntohs(family == AF_INET ? four.sin_port : six.sin6_port);
    return s;
}

static void serve(const int sockets[3])
{
    struct pollfd p[SOCKETS];
    for (unsigned i = 0; i < SOCKETS; i++)
        p[i] = (struct pollfd){.fd = i < 3 ? sockets[i] : -1, .events = POLLIN};
    static uint8_t data[65536];
    pid_t parent = getppid();
    // Ends with its parent, however that ends.
    while (getppid() == parent) {
        if (poll(p, SOCKETS, 500) <= 0)
            continue;
        if (p[0].revents & POLLIN) {
            int c = accept(p[0].fd, nullptr, nullptr);
            unsigned i = 3;
            while (i < SOCKETS && p[i].fd >= 0)
                i++;
            if (i < SOCKETS)
                p[i].fd = c;
            else if (c >= 0)
                close(c);
        }
        for (unsigned i = 1; i < 3; i++) {
            if (!(p[i].revents & POLLIN))
                continue;
            struct sockaddr_storage from;
            socklen_t size = sizeof from;
            ssize_t n = recvfrom(p[i].fd, data, sizeof data, 0, (struct sockaddr *)&from, &size);
            if (n >= 0)
                (void)sendto(p[i].fd, data, (size_t)n, 0, (struct sockaddr *)&from, size);
        }
        for (unsigned i = 3; i < SOCKETS; i++) {
            if (p[i].fd < 0 || !p[i].revents)
                continue;
            ssize_t n = read(p[i].fd, data, sizeof data);
            ssize_t at = 0;
            while (at < n) {
                ssize_t k = write(p[i].fd, data + at, (size_t)(n - at));
                if (k <= 0)
                    break;
                at += k;
            }
            if (n <= 0 || at < n) {
                close(p[i].fd);
                p[i].fd = -1;
            }
        }
    }
}

struct netpeer netpeer_start(void)
{
    struct netpeer peer = {};
    uint16_t port = 0;
    int sockets[3];
    sockets[0] = bound(AF_INET6, SOCK_STREAM, &peer.tcp6);
    sockets[1] = bound(AF_INET, SOCK_DGRAM, &port);
    peer.udp = port;
    sockets[2] = bound(AF_INET6, SOCK_DGRAM, &port);
    if (sockets[0] < 0 || sockets[1] < 0 || sockets[2] < 0 || listen(sockets[0], CONNECTIONS))
        die("the host has no loopback to serve the guest on");
    fflush(nullptr);
    pid_t pid = fork();
    if (pid < 0)
        die("cannot fork");
    if (!pid) {
        signal(SIGPIPE, SIG_IGN);
        serve(sockets);
        _exit(0);
    }
    peer.pid = pid;
    for (unsigned i = 0; i < 3; i++)
        close(sockets[i]);
    return peer;
}

void netpeer_stop(struct netpeer *p)
{
    if (!p->pid)
        return;
    kill(p->pid, SIGTERM);
    waitpid(p->pid, nullptr, 0);
    p->pid = 0;
}
