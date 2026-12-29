// SPDX-License-Identifier: BSD-2-Clause
// Needs two libraries that export one name: refused.
#include <base/base.h>
#include <urt/runtime.h>

int vx_main(void)
{
    base_mark('!');
    return 66;
}
