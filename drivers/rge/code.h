// SPDX-License-Identifier: BSD-2-Clause
// Realtek's code for the RTL8126_2, compiled in (platform §3.7). code.c holds
// it, under its own notice.
#pragma once
#include <stdint.h>

// The MAC microcontroller's breakpoints: a register and its value, each. The
// first 256 are on its RAM page 0, the rest on page 1; the last four values are
// the code's version.
extern const uint16_t rge_mac_code_regs[], rge_mac_code_values[];
extern const unsigned rge_mac_code_count;
// The PHY's RAM code and its version: pairs of register and value.
extern const uint16_t rge_phy_code[];
extern const unsigned rge_phy_code_count; // pairs
#define RGE_PHY_CODE_VERSION 0x0060u
