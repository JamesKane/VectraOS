// SPDX-License-Identifier: BSD-2-Clause
#include <urt/dl.h>
#include "internal.h"

static _Thread_local char error[160];
static _Thread_local bool failed;

static const struct vx_ld *loader(void)
{
    if (urt_ld)
        return urt_ld;
    static const char none[] = "a static program loads nothing";
    for (unsigned i = 0; i < sizeof none; i++)
        error[i] = none[i];
    failed = true;
    return nullptr;
}

void *vx_dlopen(const char *path)
{
    const struct vx_ld *ld = loader();
    void *library = ld ? ld->open(path, error, sizeof error) : nullptr;
    failed = failed || !library;
    return library;
}

void *vx_dlsym(void *library, const char *name)
{
    const struct vx_ld *ld = loader();
    void *found = ld ? ld->symbol(library, name, error, sizeof error) : nullptr;
    failed = failed || !found;
    return found;
}

int vx_dlclose(void *library)
{
    const struct vx_ld *ld = loader();
    int result = ld ? ld->close(library, error, sizeof error) : -1;
    failed = failed || result;
    return result;
}

const char *vx_dlerror(void)
{
    if (!failed)
        return nullptr;
    failed = false;
    return error;
}
