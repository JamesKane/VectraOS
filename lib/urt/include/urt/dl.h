// SPDX-License-Identifier: BSD-2-Clause
// Plugins (system §11.8): dlopen and its siblings with their usual meaning, in
// a dynamic program. A library is named "lib<name>.so" or by a path ("/lib/..."),
// and must be one the launcher handed over as executable.
#pragma once
#include <rt/export.h>

// The library, its dependencies loaded and initialized, or null. A second open
// gives the same one.
VX_EXPORT void *vx_dlopen(const char *path);
// The address of a name the library or one it needs exports, or null; of a
// thread-local, the calling thread's.
VX_EXPORT void *vx_dlsym(void *library, const char *name);
// Unmaps at the last close, unless it was loaded at start. 0, or -1.
VX_EXPORT int vx_dlclose(void *library);
// Why the calling thread's last call of these failed, or null; reading clears
// it.
VX_EXPORT const char *vx_dlerror(void);
