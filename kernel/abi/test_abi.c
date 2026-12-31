// SPDX-License-Identifier: BSD-2-Clause
// The description is consistent with itself (M01-1 §7).
#include <abi/abi.h>
#include <rt/test.h>

static const unsigned numbers[] = {
#define VX_OP(number, name, milestone, a0, a1, a2) number,
#include <abi/abi.def>
#undef VX_OP
};

int main(void)
{
    // Dense from 1, in order.
    for (unsigned i = 0; i < sizeof numbers / sizeof numbers[0]; i++)
        CHECK(numbers[i] == i + 1);
    CHECK(VX_OP_END == 93);
    CHECK(VX_OP_addr_wait == 32 && VX_OP_call == 48 && VX_OP_debug_stop == 62);
    CHECK(offsetof(struct vx_received, msg) == 32);
    CHECK(offsetof(struct vx_support, frames_total) == 8 * 8);
    CHECK(offsetof(struct vx_support, core) == 16 * 8);
    CHECK(VX_SUPPORT_PAGE >= VX_USER_HIGH);
    return TEST_RESULT();
}
