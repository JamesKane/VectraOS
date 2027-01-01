// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from FreeBSD's rge(4) (sys/dev/rge), which is OpenBSD's:
//
// Copyright (c) 2019, 2020, 2025 Kevin Lo <kevlo@openbsd.org>
//
//
// Permission to use, copy, modify, and distribute this software for any
// purpose with or without fee is hereby granted, provided that the above
// copyright notice and this permission notice appear in all copies.
//
// THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
// WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
// MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
// ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
// WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
// ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
// OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
//
// The RTL8126 as the driver uses it: the registers (BAR 2's), and the chip
// brought up, stopped and asked about its link. Registers are reached through
// struct rge_hw, so that a host test stands a model in for the chip.
#pragma once
#include <stdint.h>

#define RGE_BAR 2
#define RGE_REGISTERS 0x7000u // what is mapped of it

#define RGE_MAC0 0x0000u
#define RGE_MAC4 0x0004u
#define RGE_MAR0 0x0008u
#define RGE_MAR4 0x000cu
#define RGE_TXDESC_LO 0x0020u
#define RGE_TXDESC_HI 0x0024u
#define RGE_INT_CFG0 0x0034u
#define RGE_CMD 0x0037u
#define RGE_IMR 0x0038u
#define RGE_ISR 0x003cu
#define RGE_TXCFG 0x0040u
#define RGE_RXCFG 0x0044u
#define RGE_EECMD 0x0050u
#define RGE_CFG1 0x0052u
#define RGE_CFG5 0x0056u
#define RGE_TDFNR 0x0057u
#define RGE_TIMERINT0 0x0058u
#define RGE_TIMERINT1 0x005cu
#define RGE_CSIDR 0x0064u
#define RGE_CSIAR 0x0068u
#define RGE_PHYSTAT 0x006cu
#define RGE_PMCH 0x006fu
#define RGE_INT_CFG1 0x007au
#define RGE_TIMERINT2 0x008cu
#define RGE_TXSTART 0x0090u
#define RGE_MACOCP 0x00b0u
#define RGE_PHYOCP 0x00b8u
#define RGE_DLLPR 0x00d0u
#define RGE_TWICMD 0x00d2u
#define RGE_MCUCMD 0x00d3u
#define RGE_RXMAXSIZE 0x00dau
#define RGE_CPLUSCMD 0x00e0u
#define RGE_IM 0x00e2u
#define RGE_RXDESC_LO 0x00e4u
#define RGE_RXDESC_HI 0x00e8u
#define RGE_PPSW 0x00f2u
#define RGE_TIMERINT3 0x00f4u
#define RGE_INTMITI(i) (0x0a00u + (i) * 4u)
#define RGE_ADDR0 0x19e0u
#define RGE_ADDR1 0x19e4u
#define RGE_RSS_CTRL 0x4500u
#define RGE_RXQUEUE_CTRL 0x4800u
#define RGE_EEE_TXIDLE_TIMER 0x6048u

#define RGE_CMD_TXENB 0x04u
#define RGE_CMD_RXENB 0x08u
#define RGE_CMD_RESET 0x10u
#define RGE_CMD_STOPREQ 0x80u
#define RGE_PPSW_RXDV_GATE 0x08u
#define RGE_MCUCMD_EMPTY 0x30u // both FIFOs
#define RGE_MCUCMD_IS_OOB 0x80u

#define RGE_ISR_RX_OK 0x0001u
#define RGE_ISR_RX_ERR 0x0002u
#define RGE_ISR_TX_OK 0x0004u
#define RGE_ISR_TX_ERR 0x0008u
#define RGE_ISR_LINKCHG 0x0020u
#define RGE_ISR_TX_DESC_UNAVAIL 0x0080u
#define RGE_ISR_PCS_TIMEOUT 0x4000u
#define RGE_ISR_SYSTEM_ERR 0x8000u
#define RGE_INTRS                                                                                  \
    (RGE_ISR_RX_OK | RGE_ISR_RX_ERR | RGE_ISR_TX_OK | RGE_ISR_TX_ERR | RGE_ISR_LINKCHG |           \
     RGE_ISR_TX_DESC_UNAVAIL | RGE_ISR_PCS_TIMEOUT | RGE_ISR_SYSTEM_ERR)

#define RGE_PHYSTAT_LINK 0x0002u
#define RGE_PHYSTAT_100 0x0008u
#define RGE_PHYSTAT_1000 0x0010u
#define RGE_PHYSTAT_2500 0x0400u
#define RGE_PHYSTAT_5000 0x1000u

// TXCFG's revision bits, and the one chip driven: the RTL8126_2.
#define RGE_TXCFG_HWREV 0x7cf00000u
#define RGE_HWREV_8126_2 0x64a00000u

// A descriptor: eight words, the chip's while OWN is set. Transmit: status,
// VLAN, the address. Receive: the address at word 4, status at word 7.
struct rge_desc {
    volatile uint32_t word[8];
};
#define RGE_DESC_OWN 0x80000000u
#define RGE_DESC_EOR 0x40000000u // the ring's last
#define RGE_DESC_SOF 0x20000000u // transmit
#define RGE_DESC_EOF 0x10000000u
#define RGE_DESC_TXERR 0x00800000u
#define RGE_DESC_RXSOF 0x02000000u
#define RGE_DESC_RXEOF 0x01000000u
#define RGE_DESC_RXERR 0x00100000u
#define RGE_DESC_LENGTH 0x00003fffu // receive: with the FCS

// The largest the chip is told to receive, which is each buffer's size.
#define RGE_RX_BYTES 2048u

// How the registers are reached: mmio.c's over BAR 2, or a test's model.
struct rge_hw {
    uint32_t (*read)(void *ctx, uint32_t reg, unsigned width);
    void (*write)(void *ctx, uint32_t reg, unsigned width, uint32_t value);
    void (*sleep)(void *ctx, uint32_t us);
    void *ctx;
};

struct drv;
// The registers of the device d was granted. False: they were not.
bool rge_map(struct rge_hw *hw, struct drv *d);

enum rge_code { RGE_CODE_NONE, RGE_CODE_HELD, RGE_CODE_LOADED };

struct rge_chip {
    struct rge_hw hw;
    // Of the last bring-up: what was done with Realtek's code, and whether a
    // link that was up was left so.
    enum rge_code mac_code, phy_code;
    bool link_kept;
    bool judged, found; // rge_judge's answer, for the next start
    bool stuck;         // a handshake never ended: nothing more is asked of the PHY
};

uint32_t rge_read(struct rge_chip *c, uint32_t reg, unsigned width);
void rge_write(struct rge_chip *c, uint32_t reg, unsigned width, uint32_t value);

bool rge_supported(struct rge_chip *c);
void rge_mac_address(struct rge_chip *c, uint8_t mac[6]);
// Receive off, the RXDV gate shut, the chip reset: it holds no address of the
// host's afterwards. False: the reset did not end.
bool rge_stop(struct rge_chip *c);
// Whether the PHY is linked as a start would leave it, asked before anything is
// reset; the next start goes by it. Without it a start asks for itself.
void rge_judge(struct rge_chip *c);
// From a chip that is stopped (rge_stop) to receiving and transmitting over the
// rings at these device addresses, interrupts unmasked; a link found up as it
// would be left is kept. Null, or why not.
const char *rge_start(struct rge_chip *c, const uint8_t mac[6], uint64_t rx_ring, uint64_t tx_ring);
// The link's speed in Mb/s; 0: down.
unsigned rge_link(struct rge_chip *c);
