// SPDX-License-Identifier: BSD-2-Clause
// Opened by another library's initializer.
#include <base/base.h>

[[gnu::constructor]] static void up(void)
{
    base_mark('l');
}
