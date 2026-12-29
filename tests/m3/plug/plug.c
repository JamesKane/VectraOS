// SPDX-License-Identifier: BSD-2-Clause
// A plugin with thread-local storage of its own: initialised data, zeroed data
// and an exported one.
#include <base/base.h>
#include <plugapi/plug.h>
#include <urt/runtime.h>

VX_EXPORT _Thread_local uint64_t plug_local = 7;
static _Thread_local uint64_t hidden = 100;
static _Thread_local uint64_t zeroed[600]; // more than a page
static int opened;

VX_EXPORT int plug_run(const struct plug_host *host);
VX_EXPORT int plug_opened(void);

int plug_opened(void)
{
    return opened;
}

int plug_run(const struct plug_host *host)
{
    bool fresh = plug_local == 7 && hidden == 100 && !zeroed[0] && !zeroed[599];
    // A library's thread-local from a library opened later, and the runtime's.
    fresh = fresh && base_local == 42 && vx_thread_id() != 0;
    plug_local = 8;
    hidden = zeroed[0] = zeroed[599] = vx_thread_id();
    host->say("plug_run");
    return fresh && host->number == 3 && hidden == zeroed[599] ? 0 : 1;
}

[[gnu::constructor]] static void up(void)
{
    opened = plug_local == 7 && hidden == 100;
    base_mark('g');
}

[[gnu::destructor]] static void down(void)
{
    base_mark('x');
}
