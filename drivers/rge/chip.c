// SPDX-License-Identifier: BSD-2-Clause
//
// Derived from FreeBSD's rge(4) (sys/dev/rge: if_rge.c, if_rge_hw.c), which is
// OpenBSD's; the register sequences are Realtek's.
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
// The order of a start: the chip stopped (the RXDV gate shut, reset), taken from
// its management firmware, its PHY powered, its microcontroller given Realtek's
// code, reset again; the PHY configured; then the MAC, the rings, the gate
// opened, autonegotiation and receive and transmit.
//
// Keeping a link (a board fact: a warm boot's link is kept, which saves 3 s):
// a PHY found linked, with Realtek's code and advertising as we would, is
// neither reset nor made to autonegotiate again.
#include "code.h"
#include "rge.h"

// A standard MII register (IEEE 802.3 clause 22), which is the PHY's at 0xa400.
#define MII(reg) ((uint16_t)(((0xa40u + (reg) / 8u) << 4) + ((reg) % 8u) * 2u))
#define BMCR MII(0u)
#define ANAR MII(4u)
#define GTCR MII(9u)
#define BMCR_RESET 0x8000u
#define BMCR_AUTOEN 0x1000u
#define BMCR_STARTNEG 0x0200u

// Advertised: 10 and 100 Mb/s both duplexes with pause, and 1000. Not 2.5 or
// 5 Gb/s (the bits of 0xa5d4): a gigabit partner offered them took 16 s to
// link, on this board.
#define ADVERTISED 0x0de0u
#define ADVERTISED_GIGABIT 0x0300u
#define MULTIGIGABIT 0x0180u

#define TRIES 20000u // of a handshake, 1 us apart

uint32_t rge_read(struct rge_chip *c, uint32_t reg, unsigned width)
{
    return c->hw.read(c->hw.ctx, reg, width);
}

void rge_write(struct rge_chip *c, uint32_t reg, unsigned width, uint32_t value)
{
    c->hw.write(c->hw.ctx, reg, width, value);
}

static void delay(struct rge_chip *c, uint32_t us)
{
    c->hw.sleep(c->hw.ctx, us);
}

static void set(struct rge_chip *c, uint32_t reg, unsigned width, uint32_t bits)
{
    rge_write(c, reg, width, rge_read(c, reg, width) | bits);
}

static void clear(struct rge_chip *c, uint32_t reg, unsigned width, uint32_t bits)
{
    rge_write(c, reg, width, rge_read(c, reg, width) & ~bits);
}

// Up to tries times, every us apart, until the register's bits of mask are want.
static bool wait_for(struct rge_chip *c, uint32_t reg, unsigned width, uint32_t mask, uint32_t want,
                     unsigned tries, uint32_t us)
{
    for (unsigned i = 0; i < tries; i++) {
        if ((rge_read(c, reg, width) & mask) == want)
            return true;
        delay(c, us);
    }
    return false;
}

// ---- the MAC's and PHY's own spaces (OCP) ----

static void write_mac(struct rge_chip *c, uint16_t reg, uint16_t value)
{
    rge_write(c, RGE_MACOCP, 4, (uint32_t)(reg >> 1) << 16 | value | 0x80000000u);
}

static uint16_t read_mac(struct rge_chip *c, uint16_t reg)
{
    rge_write(c, RGE_MACOCP, 4, (uint32_t)(reg >> 1) << 16);
    return (uint16_t)rge_read(c, RGE_MACOCP, 4);
}

static void mac_bits(struct rge_chip *c, uint16_t reg, uint16_t off, uint16_t on)
{
    write_mac(c, reg, (uint16_t)((read_mac(c, reg) & ~off) | on));
}

// A write has ended when the busy bit clears, a read when it sets.
static void write_phy(struct rge_chip *c, uint16_t reg, uint16_t value)
{
    if (c->stuck)
        return;
    rge_write(c, RGE_PHYOCP, 4, (uint32_t)(reg >> 1) << 16 | value | 0x80000000u);
    c->stuck = !wait_for(c, RGE_PHYOCP, 4, 0x80000000u, 0, TRIES, 1);
}

static uint16_t read_phy(struct rge_chip *c, uint16_t reg)
{
    if (c->stuck)
        return 0;
    rge_write(c, RGE_PHYOCP, 4, (uint32_t)(reg >> 1) << 16);
    for (unsigned i = 0; i < TRIES; i++) {
        uint32_t v = rge_read(c, RGE_PHYOCP, 4);
        if (v & 0x80000000u)
            return (uint16_t)v;
        delay(c, 1);
    }
    c->stuck = true;
    return 0;
}

static void phy_bits(struct rge_chip *c, uint16_t reg, uint16_t off, uint16_t on)
{
    write_phy(c, reg, (uint16_t)((read_phy(c, reg) & ~off) | on));
}

static bool wait_phy(struct rge_chip *c, uint16_t reg, uint16_t mask, uint16_t want, unsigned tries,
                     uint32_t us)
{
    for (unsigned i = 0; i < tries && !c->stuck; i++) {
        if ((read_phy(c, reg) & mask) == want)
            return true;
        delay(c, us);
    }
    return false;
}

// The function's extended configuration space, through the chip's window.
static void write_csi(struct rge_chip *c, uint32_t reg, uint32_t value)
{
    rge_write(c, RGE_CSIDR, 4, value);
    rge_write(c, RGE_CSIAR, 4, (reg & 0xfffu) | 0xfu << 12 | 0x80000000u);
    (void)wait_for(c, RGE_CSIAR, 4, 0x80000000u, 0, TRIES, 1);
    delay(c, 20);
}

static uint32_t read_csi(struct rge_chip *c, uint32_t reg)
{
    rge_write(c, RGE_CSIAR, 4, (reg & 0xfffu) | 0xfu << 12);
    (void)wait_for(c, RGE_CSIAR, 4, 0x80000000u, 0x80000000u, TRIES, 1);
    delay(c, 20);
    return rge_read(c, RGE_CSIDR, 4);
}

// ---- reset ----

static bool reset(struct rge_chip *c)
{
    clear(c, RGE_RXCFG, 4, 0x3f);
    set(c, RGE_PPSW, 1, RGE_PPSW_RXDV_GATE);
    set(c, RGE_CMD, 1, RGE_CMD_STOPREQ);
    delay(c, 200);
    (void)wait_for(c, RGE_MCUCMD, 1, RGE_MCUCMD_EMPTY, RGE_MCUCMD_EMPTY, 3000, 50);
    (void)wait_for(c, RGE_IM, 2, 0x0103, 0x0103, 3000, 50);
    rge_write(c, RGE_CMD, 1, rge_read(c, RGE_CMD, 1) & (RGE_CMD_TXENB | RGE_CMD_RXENB));
    rge_write(c, RGE_CMD, 1, RGE_CMD_RESET);
    return wait_for(c, RGE_CMD, 1, RGE_CMD_RESET, 0, 100, 100);
}

// Interrupts masked and cleared, the timers stopped, then reset.
static bool hardware_reset(struct rge_chip *c)
{
    rge_write(c, RGE_IMR, 4, 0);
    rge_write(c, RGE_ISR, 4, rge_read(c, RGE_ISR, 4));
    rge_write(c, RGE_TIMERINT0, 4, 0);
    rge_write(c, RGE_TIMERINT1, 4, 0);
    rge_write(c, RGE_TIMERINT2, 4, 0);
    rge_write(c, RGE_TIMERINT3, 4, 0);
    return reset(c);
}

bool rge_stop(struct rge_chip *c)
{
    clear(c, RGE_RXCFG, 4, 0x3f);
    if (!hardware_reset(c))
        return false;
    mac_bits(c, 0xc0ac, 0x1f80, 0);
    return !(rge_read(c, RGE_CMD, 1) & (RGE_CMD_TXENB | RGE_CMD_RXENB));
}

// ---- Realtek's code ----

// The page of the MAC microcontroller's RAM its registers reach.
static void mcu_page(struct rge_chip *c, uint16_t page)
{
    mac_bits(c, 0xe446, 0x0003, page);
}

// The breakpoints written unless the chip holds their version already, then
// set, and the version stamped.
static void mac_code(struct rge_chip *c)
{
    uint64_t held = 0, ours = 0;
    mcu_page(c, 2);
    for (unsigned i = 0; i < 4; i++)
        held = held << 16 | read_mac(c, (uint16_t)(0xf9f8 + 2 * i));
    mcu_page(c, 0);
    for (unsigned i = rge_mac_code_count - 4; i < rge_mac_code_count; i++)
        ours = ours << 16 | rge_mac_code_values[i];
    c->mac_code = RGE_CODE_HELD;
    if (held != ours) {
        for (unsigned i = 0; i < 256; i++)
            write_mac(c, rge_mac_code_regs[i], rge_mac_code_values[i]);
        mcu_page(c, 1);
        for (unsigned i = 256; i < rge_mac_code_count; i++)
            write_mac(c, rge_mac_code_regs[i], rge_mac_code_values[i]);
        c->mac_code = RGE_CODE_LOADED;
    }
    write_mac(c, 0xfc26, 0x8000);
    write_mac(c, 0xfc2c, 0x14a4);
    write_mac(c, 0xfc2e, 0x4176);
    write_mac(c, 0xfc30, 0x41fc);
    write_mac(c, 0xfc32, 0x4298);
    write_mac(c, 0xfc3a, 0x234a);
    write_mac(c, 0xfc48, 0x023c);
    mcu_page(c, 2);
    for (unsigned i = 0; i < 4; i++)
        write_mac(c, (uint16_t)(0xf9fe - 2 * i), (uint16_t)(ours >> (16 * i)));
    mcu_page(c, 0);
}

// The PHY's microcontroller held for patching, or let go, and waited for.
static void patch_phy(struct rge_chip *c, bool on)
{
    phy_bits(c, 0xb820, on ? 0 : 0x0010, on ? 0x0010 : 0);
    (void)wait_phy(c, 0xb800, 0x0040, on ? 0x0040 : 0, 1000, 100);
}

static uint16_t phy_code_held(struct rge_chip *c)
{
    write_phy(c, 0xa436, 0x801e);
    return read_phy(c, 0xa438);
}

static void phy_code(struct rge_chip *c)
{
    c->phy_code = RGE_CODE_HELD;
    if (phy_code_held(c) == RGE_PHY_CODE_VERSION)
        return;
    c->phy_code = RGE_CODE_LOADED;
    patch_phy(c, true);
    for (unsigned i = 0; i < rge_phy_code_count; i++)
        write_phy(c, rge_phy_code[2 * i], rge_phy_code[2 * i + 1]);
    patch_phy(c, false);
    write_phy(c, 0xa436, 0x801e);
    write_phy(c, 0xa438, RGE_PHY_CODE_VERSION);
}

// ---- the PHY's tuning (rge_phy_config_mac_r26_2) ----

// An extended register, reached through select and the word after it: its high
// byte set.
static void high_byte(struct rge_chip *c, uint16_t select, uint16_t index, uint8_t high)
{
    write_phy(c, select, index);
    phy_bits(c, (uint16_t)(select + 2), 0xff00, (uint16_t)(high << 8));
}

struct tune {
    uint16_t index;
    uint8_t high;
};

static void high_bytes(struct rge_chip *c, const struct tune *t, unsigned n)
{
    for (unsigned i = 0; i < n; i++)
        high_byte(c, 0xb87c, t[i].index, t[i].high);
}

static void words(struct rge_chip *c, uint16_t reg, const uint16_t *value, unsigned n)
{
    for (unsigned i = 0; i < n; i++)
        write_phy(c, reg, value[i]);
}

static void tune_phy(struct rge_chip *c)
{
    static const struct tune first[] = {{0x8647, 0xe6}, {0x8036, 0x30}, {0x8078, 0x30}};
    static const struct tune second[] = {{0x8ffd, 0x01}, {0x8ffe, 0x02}, {0x8fff, 0x04}};
    static const struct tune third[] = {{0x814b, 0x11}, {0x814d, 0x11}, {0x814f, 0x0b},
                                        {0x8142, 0x01}, {0x8144, 0x01}, {0x8150, 0x01},
                                        {0x8118, 0x07}, {0x811a, 0x07}, {0x811c, 0x05},
                                        {0x810f, 0x01}, {0x8111, 0x01}, {0x811d, 0x01}};
    static const uint16_t at_8f9c[] = {0x0005, 0x0000, 0x00ed, 0x0502, 0x0b00, 0xd401};
    static const uint16_t at_8566[] = {0x003f, 0x3f02, 0x023c, 0x3b0a, 0x1c00,
                                       0x0000, 0x0000, 0x0000, 0x0000};
    static const uint16_t b87e[] = {
        0x03ed, 0x03ff, 0x0009, 0x03fe, 0x000b, 0x0021, 0x03f7, 0x03b8, 0x03e0, 0x0049, 0x0049,
        0x03e0, 0x03b8, 0x03f7, 0x0021, 0x000b, 0x03fe, 0x0009, 0x03ff, 0x03ed, 0x82a0, 0x000e,
        0x03fe, 0x03ed, 0x0006, 0x001a, 0x03f1, 0x03d8, 0x0023, 0x0054, 0x0322, 0x00dd, 0x03ab,
        0x03dc, 0x0027, 0x000e, 0x03e5, 0x03f9, 0x0012, 0x0001, 0x03f1};

    phy_bits(c, 0xa442, 0, 0x0800);
    high_byte(c, 0xa436, 0x8183, 0x59);
    phy_bits(c, 0xa654, 0, 0x0800);
    phy_bits(c, 0xb648, 0, 0x4000);
    phy_bits(c, 0xad2c, 0, 0x8000);
    phy_bits(c, 0xad94, 0, 0x0020);
    phy_bits(c, 0xada0, 0, 0x0002);
    phy_bits(c, 0xae06, 0xfc00, 0x7c00);
    high_bytes(c, first, 3);
    write_phy(c, 0xb87c, 0x89e9);
    phy_bits(c, 0xb87e, 0, 0xff00);
    high_bytes(c, second, 3);
    high_byte(c, 0xa436, 0x8018, 0x77);
    write_phy(c, 0xa436, 0x8f9c);
    words(c, 0xa438, at_8f9c, sizeof at_8f9c / 2);
    high_byte(c, 0xa436, 0x8fa8, 0x29);
    high_bytes(c, third, sizeof third / sizeof *third);
    phy_bits(c, 0xad1c, 0, 0x0100);
    phy_bits(c, 0xade8, 0xffc0, 0x1400);
    high_byte(c, 0xb87c, 0x864b, 0x9d);
    high_byte(c, 0xb87c, 0x862c, 0x12);
    write_phy(c, 0xa436, 0x8566);
    words(c, 0xa438, at_8566, sizeof at_8566 / 2);
    phy_bits(c, 0xad9c, 0, 0x0020);
    high_byte(c, 0xb87c, 0x8122, 0x0c);
    write_phy(c, 0xb87c, 0x82c8);
    words(c, 0xb87e, b87e, 20);
    high_byte(c, 0xb87c, 0x80ef, 0x0c);
    words(c, 0xb87e, b87e + 20, sizeof b87e / 2 - 20);
    phy_bits(c, 0xa430, 0, 0x0003);
    phy_bits(c, 0xb54c, 0xffc0, 0x3700);
    phy_bits(c, 0xb648, 0, 0x0040);
    high_byte(c, 0xb87c, 0x8082, 0x5d);
    high_byte(c, 0xb87c, 0x807c, 0x50);
    high_byte(c, 0xb87c, 0x809d, 0x50);
}

// ---- bring-up ----

// Writes to the configuration registers (CFG*, INT_CFG*) allowed.
static void unlock_config(struct rge_chip *c, bool on)
{
    if (on)
        set(c, RGE_EECMD, 1, 0xc0);
    else
        clear(c, RGE_EECMD, 1, 0xc0);
}

static void no_aspm_clkreq(struct rge_chip *c)
{
    bool locked = (rge_read(c, RGE_EECMD, 1) & 0xc0) != 0xc0;
    if (locked)
        unlock_config(c, true);
    clear(c, RGE_INT_CFG0, 1, 0x08);
    clear(c, RGE_CFG5, 1, 0x01);
    if (locked)
        unlock_config(c, false);
}

// From out-of-band mode, where the chip's management firmware has it.
static bool exit_oob(struct rge_chip *c)
{
    write_mac(c, 0xc0bc, 0x00ff); // RealWoW off
    if (!reset(c))
        return false;
    clear(c, RGE_MCUCMD, 1, RGE_MCUCMD_IS_OOB);
    mac_bits(c, 0xe8de, 0x4000, 0);
    (void)wait_for(c, RGE_TWICMD, 2, 0x0200, 0x0200, 10, 100);
    write_mac(c, 0xc0aa, 0x07d0);
    write_mac(c, 0xc0a6, 0x01b5);
    write_mac(c, 0xc01e, 0x5555);
    (void)wait_for(c, RGE_TWICMD, 2, 0x0200, 0x0200, 10, 100);
    if (read_mac(c, 0xd42c) & 0x0100) {
        (void)wait_phy(c, 0xa420, 7, 2, 100, 1000);
        mac_bits(c, 0xd42c, 0x0100, 0);
        phy_bits(c, 0xa466, 0x0001, 0);
        phy_bits(c, 0xa468, 0x000a, 0);
    }
    return true;
}

// The PHY powered, the MAC's microcontroller stopped and given its code.
static bool hardware_init(struct rge_chip *c)
{
    set(c, RGE_PMCH, 1, 0xc0);
    write_phy(c, BMCR, BMCR_AUTOEN);
    (void)wait_phy(c, 0xa420, 7, 3, 100, 1000);
    no_aspm_clkreq(c);
    clear(c, 0xf1, 1, 0x80);
    mac_bits(c, 0xd40a, 0x0010, 0); // UPS off
    // The microcontroller: its break points cleared and it off.
    write_mac(c, 0xfc48, 0);
    for (uint16_t reg = 0xfc28; reg < 0xfc48; reg += 2)
        write_mac(c, reg, 0);
    delay(c, 3000);
    write_mac(c, 0xfc26, 0);
    mac_code(c);
    write_csi(c, 0x108, read_csi(c, 0x108) | 0x00100000); // PCIe error status
    return hardware_reset(c);
}

// Whether the PHY is linked as we would leave it.
static bool found_up(struct rge_chip *c)
{
    return rge_link(c) && phy_code_held(c) == RGE_PHY_CODE_VERSION &&
           (read_phy(c, ANAR) & 0x0fe0) == ADVERTISED && (read_phy(c, GTCR) & 0x0200) == 0x0200 &&
           !(read_phy(c, 0xa5d4) & MULTIGIGABIT);
}

void rge_judge(struct rge_chip *c)
{
    c->stuck = false;
    c->found = found_up(c);
    c->judged = true;
    // A PHY that does not answer yet may once it is powered.
    c->stuck = false;
}

static const char *configure_phy(struct rge_chip *c)
{
    if (!c->link_kept) {
        phy_bits(c, ANAR, 0x01e0, 0);
        phy_bits(c, GTCR, 0x0300, 0);
        phy_bits(c, 0xa5d4, MULTIGIGABIT, 0);
        write_phy(c, BMCR, BMCR_RESET | BMCR_AUTOEN | BMCR_STARTNEG);
        if (!wait_phy(c, BMCR, BMCR_RESET, 0, 2500, 1000))
            return "its PHY does not come out of reset";
    }
    phy_code(c);
    tune_phy(c);
    phy_bits(c, 0xa5b4, 0x8000, 0); // legacy force mode off
    phy_bits(c, 0xa430, 0x0004, 0); // ALDPS off
    // EEE off, and advanced EEE.
    mac_bits(c, 0xe040, 0x0003, 0);
    phy_bits(c, 0xa5d0, 0x0006, 0);
    phy_bits(c, 0xa6d4, 0x0003, 0);
    phy_bits(c, 0xa6d8, 0x0010, 0);
    phy_bits(c, 0xa428, 0x0080, 0);
    phy_bits(c, 0xa4a2, 0x0200, 0);
    mac_bits(c, 0xe052, 0x0001, 0);
    phy_bits(c, 0xa442, 0x3000, 0);
    phy_bits(c, 0xa430, 0x8000, 0);
    return nullptr;
}

static void autonegotiate(struct rge_chip *c)
{
    phy_bits(c, 0xa428, 0x0200, 0); // Gigabit Lite off
    phy_bits(c, 0xa5ea, 0x0007, 0);
    write_phy(c, ANAR, ADVERTISED);
    write_phy(c, GTCR, ADVERTISED_GIGABIT);
    phy_bits(c, 0xa5d4, MULTIGIGABIT, 0);
    write_phy(c, BMCR, BMCR_RESET | BMCR_AUTOEN | BMCR_STARTNEG);
}

// The MAC over its rings, the gate opened, the filter set.
static void configure_mac(struct rge_chip *c, uint64_t rx_ring, uint64_t tx_ring)
{
    unlock_config(c, true);
    clear(c, 0xf1, 1, 0x80);
    no_aspm_clkreq(c);
    rge_write(c, RGE_EEE_TXIDLE_TIMER, 2, 1500 + 14 + 32);
    rge_write(c, RGE_RXDESC_LO, 4, (uint32_t)rx_ring);
    rge_write(c, RGE_RXDESC_HI, 4, (uint32_t)(rx_ring >> 32));
    rge_write(c, RGE_TXDESC_LO, 4, (uint32_t)tx_ring);
    rge_write(c, RGE_TXDESC_HI, 4, (uint32_t)(tx_ring >> 32));
    rge_write(c, RGE_RXCFG, 4, 0x41200d00); // 32-byte receive descriptors
    rge_write(c, RGE_TXCFG, 4, 0x03000700);
    write_csi(c, 0x70c, (read_csi(c, 0x70c) & ~0x3f000000u) | 0x27000000u);
    write_csi(c, 0x890, read_csi(c, 0x890) & ~1u); // L1 timeout off
    rge_write(c, RGE_RSS_CTRL, 1, 0);
    clear(c, RGE_RXQUEUE_CTRL, 2, 0x001c); // one queue
    clear(c, RGE_CFG1, 1, 0x10);           // speed down off
    write_mac(c, 0xc140, 0xffff);
    write_mac(c, 0xc142, 0xffff);
    mac_bits(c, 0xeb58, 0, 0x0001); // 32-byte transmit descriptors
    clear(c, 0xd8, 1, 0x02);
    mac_bits(c, 0xe614, 0x0700, 0x0300);
    mac_bits(c, 0xe63e, 0x0c00, 0);
    mac_bits(c, 0xe63e, 0x0030, 0x0020);
    mac_bits(c, 0xc0b4, 0x0001, 0);
    mac_bits(c, 0xc0b4, 0, 0x0001);
    mac_bits(c, 0xc0b4, 0, 0x000c);
    mac_bits(c, 0xeb6a, 0x00ff, 0x0033);
    mac_bits(c, 0xeb50, 0x03e0, 0x0040);
    mac_bits(c, 0xe056, 0x00f0, 0);
    rge_write(c, RGE_TDFNR, 1, 0x10);
    mac_bits(c, 0xe040, 0x1000, 0);
    mac_bits(c, 0xea1c, 0x0003, 0x0001);
    write_mac(c, 0xe0c0, 0x4000);
    mac_bits(c, 0xe052, 0, 0x0060);
    mac_bits(c, 0xe052, 0x0088, 0);
    mac_bits(c, 0xd430, 0x0fff, 0x045f);
    set(c, RGE_DLLPR, 1, 0xc0);
    mac_bits(c, 0xe080, 0x0002, 0); // EEE plus off
    mac_bits(c, 0xea1c, 0x0304, 0);
    // The TCAM's entries cleared.
    mac_bits(c, 0xeb54, 0, 0x0001);
    delay(c, 1);
    mac_bits(c, 0xeb54, 0x0001, 0);
    clear(c, 0x1880, 2, 0x0030);
    // No mitigation, by timer or count: an interrupt a completion.
    clear(c, RGE_INT_CFG0, 1, 0x01);
    rge_write(c, RGE_TIMERINT0, 4, 0);
    rge_write(c, RGE_TIMERINT1, 4, 0);
    rge_write(c, RGE_TIMERINT2, 4, 0);
    rge_write(c, RGE_TIMERINT3, 4, 0);
    for (unsigned i = 0; i < 32; i++)
        rge_write(c, RGE_INTMITI(i), 4, 0);
    clear(c, RGE_INT_CFG0, 1, 0x02 | 0x04 | 0x10);
    rge_write(c, RGE_INT_CFG1, 2, 0);
    mac_bits(c, 0xc0ac, 0, 0x1f80);
    write_mac(c, 0xe098, 0xc302);
    mac_bits(c, 0xe032, 0x0003, 0);
    write_csi(c, 0x98, read_csi(c, 0x98) & ~0x0000ff00u);
    mac_bits(c, 0xe092, 0x00ff, 0);
    clear(c, RGE_RXCFG, 4, 0x00c00000); // VLAN tags left in the frame
    clear(c, RGE_CPLUSCMD, 2, 0x0020);  // no receive checksums
    (void)rge_read(c, RGE_CPLUSCMD, 2);
    rge_write(c, RGE_RXMAXSIZE, 2, RGE_RX_BYTES);
    clear(c, RGE_PPSW, 1, RGE_PPSW_RXDV_GATE);
    delay(c, 2000);
    // Our address, broadcasts and every multicast.
    rge_write(c, RGE_RXCFG, 4, (rge_read(c, RGE_RXCFG, 4) & ~0x01u) | 0x02 | 0x04 | 0x08);
    rge_write(c, RGE_MAR0, 4, 0xffffffff);
    rge_write(c, RGE_MAR4, 4, 0xffffffff);
    no_aspm_clkreq(c);
    unlock_config(c, false);
    delay(c, 10);
}

bool rge_supported(struct rge_chip *c)
{
    return (rge_read(c, RGE_TXCFG, 4) & RGE_TXCFG_HWREV) == RGE_HWREV_8126_2;
}

void rge_mac_address(struct rge_chip *c, uint8_t mac[6])
{
    // The address the chip was programmed with, else what MAC0 holds.
    uint32_t low = rge_read(c, RGE_ADDR0, 4), high = rge_read(c, RGE_ADDR1, 2);
    if ((!low && !high) || (low == 0xffffffffu && high == 0xffffu)) {
        low = rge_read(c, RGE_MAC0, 4);
        high = rge_read(c, RGE_MAC4, 2);
    }
    for (unsigned i = 0; i < 6; i++)
        mac[i] = (uint8_t)(i < 4 ? low >> (8 * i) : high >> (8 * (i - 4)));
}

static void set_mac_address(struct rge_chip *c, const uint8_t mac[6])
{
    unlock_config(c, true);
    rge_write(c, RGE_MAC0, 4,
              (uint32_t)mac[3] << 24 | (uint32_t)mac[2] << 16 | (uint32_t)mac[1] << 8 | mac[0]);
    rge_write(c, RGE_MAC4, 4, (uint32_t)mac[5] << 8 | mac[4]);
    unlock_config(c, false);
}

const char *rge_start(struct rge_chip *c, const uint8_t mac[6], uint64_t rx_ring, uint64_t tx_ring)
{
    c->stuck = false;
    c->mac_code = c->phy_code = RGE_CODE_NONE;
    if (!c->judged)
        rge_judge(c);
    c->link_kept = c->found;
    c->judged = false;
    set_mac_address(c, mac);
    if (!exit_oob(c) || !hardware_init(c))
        return "its reset does not end";
    const char *why = configure_phy(c);
    if (why)
        return why;
    configure_mac(c, rx_ring, tx_ring);
    if (!c->link_kept)
        autonegotiate(c);
    if (c->stuck)
        return "its PHY does not answer";
    rge_write(c, RGE_CMD, 1, RGE_CMD_TXENB | RGE_CMD_RXENB);
    rge_write(c, RGE_IMR, 4, RGE_INTRS);
    rge_write(c, RGE_TIMERINT0, 4, 0);
    rge_write(c, RGE_IM, 2, 0);
    return nullptr;
}

unsigned rge_link(struct rge_chip *c)
{
    uint32_t s = rge_read(c, RGE_PHYSTAT, 2);
    if (s == 0xffff || !(s & RGE_PHYSTAT_LINK))
        return 0;
    return s & RGE_PHYSTAT_5000   ? 5000
           : s & RGE_PHYSTAT_2500 ? 2500
           : s & RGE_PHYSTAT_1000 ? 1000
           : s & RGE_PHYSTAT_100  ? 100
                                  : 10;
}
