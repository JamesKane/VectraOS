// SPDX-License-Identifier: BSD-2-Clause
// An initializer that opens libraries, itself among them, and waits for a
// thread that opens one: none of it deadlocks, since no lock of the loader is
// held while it runs (F-system-105).
#include <base/base.h>
#include <mid/mid.h>
#include <urt/dl.h>
#include <urt/runtime.h>

int mid_value(void)
{
    return 17;
}

static int opener(void *arg)
{
    (void)arg;
    return vx_dlopen("liblate.so") ? 0 : 1;
}

[[gnu::constructor]] static void up(void)
{
    base_mark('m');
    struct vx_thread t;
    bool ok = vx_dlopen("/lib/libmid.so") &&
              vx_thread_spawn(&t, opener, nullptr, nullptr) == VX_OK && vx_thread_join(&t) == 0;
    base_mark(ok ? 'n' : '?');
}
