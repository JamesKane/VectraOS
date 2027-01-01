// SPDX-License-Identifier: BSD-2-Clause
// The node's side of the remote loop scenario: it tells the host it may begin,
// and waits for as long as the host is at work, which the host ends by trusting
// a key named "done". It runs again in every system the host warm boots into.
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

// Follows the log until a line holds `want`.
static bool wait_log(struct ns *ns, const char *want)
{
    struct ns_file *f;
    if (ns_open(ns, "/svc/log/log", &f))
        return false;
    static char text[8192];
    size_t have = 0, k = strlen(want);
    for (;;) {
        uint32_t got = 0;
        if (ns_read(f, 0, text + have, (uint32_t)(sizeof text - have), NODE_IO_FLAGS_WAIT, &got) ||
            !got)
            break;
        have += got;
        for (size_t i = 0; i + k <= have; i++) {
            if (!memcmp(text + i, want, k)) {
                ns_close(f);
                return true;
            }
        }
        // What may be the start of a match stays.
        size_t stay = have < k ? have : k;
        memmove(text, text + have - stay, stay);
        have = stay;
    }
    ns_close(f);
    return false;
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    vx_print("loopcheck: the host may begin");
    bool done = wait_log(ns, "gate: trust: set done");
    vx_print("vx-check: m5.loop.host-done %s", done ? "pass" : "fail");
    return done ? 0 : 1;
}
