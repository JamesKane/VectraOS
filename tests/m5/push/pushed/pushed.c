// SPDX-License-Identifier: BSD-2-Clause
// What the remote loop scenario pushes and runs (M05-2). Its argument says what
// it does: "authority" (the default) lists what it was started with and fails if
// that is more than a pushed program may have, "exit N", "fault", "hang", and
// "log" or "net", which look at the service that its manifest names.
#include <ns/ns.h>
#include <rt/string.h>
#include <urt/runtime.h>

static int authority(void)
{
    struct vx_startup_entry e;
    unsigned self = 0, status = 0, notes = 0, members = 0, more = 0;
    for (unsigned i = 0; vx_startup_entry(i, &e); i++) {
        if (e.type == VX_START_SELF)
            self++;
        else if (e.type == VX_START_STATUS)
            status++;
        else if (e.type == VX_START_NOTES)
            notes++;
        else if (e.type == VX_START_NSDIR)
            members++;
        else if (e.type == VX_START_PROGRAM || e.type == VX_START_IMAGE)
            continue; // code, not authority
        else
            more++;
    }
    vx_print("pushed: self=%u status=%u notes=%u namespace=%u other=%u", self, status, notes,
             members, more);
    for (unsigned i = 0; vx_startup_entry(i, &e); i++) {
        if (e.type == VX_START_NSDIR)
            vx_print("pushed: mounted %s", vx_startup_name(e.arg));
    }
    return more || members ? 1 : 0;
}

static int read_log(void)
{
    struct ns *ns = ns_from_startup();
    static char text[256];
    size_t got = 0;
    if (!ns || ns_read_file(ns, "/svc/log/status", text, sizeof text - 1, &got))
        return 1;
    text[got] = '\0';
    vx_print("pushed: the log service says %s", text);
    // And nothing else is there: no node file, devmgr, gate or factotum.
    static const char *const absent[] = {"/node/key", "/svc/devmgr/ctl", "/svc/gate/status",
                                         "/svc/factotum/status", "/svc/launcher/status"};
    for (unsigned i = 0; i < sizeof absent / sizeof *absent; i++) {
        struct ns_stat s;
        if (!ns_stat(ns, absent[i], &s))
            return 2;
    }
    return 0;
}

static int see_net(void)
{
    struct ns *ns = ns_from_startup();
    struct ns_stat s;
    if (!ns || ns_stat(ns, "/svc/net/tcp", &s))
        return 1;
    vx_print("pushed: the network is there");
    // Looking at other connections takes a word it was not granted.
    return ns_stat(ns, "/svc/devmgr/ctl", &s) ? 0 : 2;
}

static unsigned number(const char *s)
{
    unsigned v = 0;
    while (s && *s >= '0' && *s <= '9')
        v = v * 10 + (unsigned)(*s++ - '0');
    return v;
}

int vx_main(void)
{
    const char *what = vx_arg(1) ? vx_arg(1) : "authority";
    if (!strcmp(what, "authority"))
        return authority();
    if (!strcmp(what, "exit")) {
        vx_print("pushed: leaving with %u", number(vx_arg(2)));
        return (int)number(vx_arg(2));
    }
    if (!strcmp(what, "log"))
        return read_log();
    if (!strcmp(what, "net"))
        return see_net();
    if (!strcmp(what, "fault")) {
        vx_print("pushed: about to fault");
        *(volatile int *)(uintptr_t)16 = 1;
    }
    vx_print("pushed: hanging");
    struct handle never = {};
    uint64_t bits;
    (void)vx_signal_create(&never);
    for (;;)
        (void)vx_signal_wait(never, 1, 0, 0, &bits);
}
