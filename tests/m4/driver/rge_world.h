// SPDX-License-Identifier: BSD-2-Clause
// A model of the RTL8126's registers, as far as the driver uses them, reading
// its rings through the stream; and the rest of what the driver stands in
// (world_core.h). It is the chip as the BSD driver and the board's record
// describe it: what only the chip knows, it cannot show.
//
// The model is harsh where the chip's behaviour is not known: a message is sent
// only for a cause raised while it is unmasked, never for unmasking one.
#pragma once
#define WORLD_BAR "mmio bar2"
#include "world_core.h"

#include "../../../drivers/rge/code.h"
#include "../../../drivers/rge/rge.h"

#define MODEL_MAC_LOW 0x22114400u // 00:44:11:22:55:66
#define MODEL_MAC_HIGH 0x00006655u

// The chip keeps its state from one instance of its driver to the next.
static struct {
    uint8_t reg[RGE_REGISTERS];
    uint16_t mac_space[0x8000], mcu[4][0x100], phy_space[0x8000], ext[0x10000];
    uint32_t csi[0x400], mac_read, phy_read;
    uint32_t hwrev;
    bool gone;   // off the bus: all ones
    bool wire;   // a cable with a partner
    bool up;     // autonegotiation has ended
    bool silent; // takes nothing to send
    bool stuck;  // a reset that never ends
    unsigned rx_at, tx_at;
    // What was seen.
    uint64_t seq, first_reset, last_reset, ring_address_at, enabled_at, gate_opened_at, mac_code_at,
        phy_code_at, unmasked_at, phy_reset_at;
    unsigned resets, ungated_resets, renegotiations, mac_code_writes, phy_code_writes;
    unsigned violations; // a ring moved while the chip was running over it
    uint8_t sent[4096];
    uint32_t sent_length;
    unsigned frames_sent, descriptors_sent;
} model;

static uint32_t reg_get(uint32_t at, unsigned width)
{
    uint32_t v = 0;
    for (unsigned i = 0; i < width; i++)
        v |= (uint32_t)model.reg[at + i] << (8 * i);
    return v;
}

static void reg_set(uint32_t at, unsigned width, uint32_t v)
{
    for (unsigned i = 0; i < width; i++)
        model.reg[at + i] = (uint8_t)(v >> (8 * i));
}

static uint64_t address_at(uint32_t low)
{
    return reg_get(low, 4) | (uint64_t)reg_get(low + 4, 4) << 32;
}

static bool running(uint32_t bits)
{
    return !model.gone && reg_get(RGE_CMD, 1) & bits;
}

static void raise_cause(uint32_t cause)
{
    reg_set(RGE_ISR, 4, reg_get(RGE_ISR, 4) | cause);
    if (reg_get(RGE_IMR, 4) & cause)
        (void)vx_signal_raise(w.line, 1);
}

static bool model_link(void)
{
    return model.wire && model.up;
}

// Autonegotiation ends, if there is a partner; and the wire comes or goes.
[[maybe_unused]] static void model_negotiated(void)
{
    model.wire = model.up = true;
    raise_cause(RGE_ISR_LINKCHG);
}

[[maybe_unused]] static void model_unplugged_wire(void)
{
    model.wire = false;
    raise_cause(RGE_ISR_LINKCHG);
}

static struct rge_desc *ring_desc(uint32_t register_low, unsigned i, uint32_t direction)
{
    return (void *)reach(address_at(register_low) + i * sizeof(struct rge_desc),
                         sizeof(struct rge_desc), direction);
}

static void model_transmit(void)
{
    if (!running(RGE_CMD_TXENB) || model.silent || !model_link())
        return;
    bool sent = false;
    for (unsigned turn = 0; turn < 128; turn++) {
        struct rge_desc *d = ring_desc(RGE_TXDESC_LO, model.tx_at, 3);
        if (!d || !(d->word[0] & RGE_DESC_OWN))
            break;
        uint32_t command = d->word[0], length = command & 0xffff;
        if (command & RGE_DESC_SOF)
            model.sent_length = 0;
        const uint8_t *at = reach(d->word[2] | (uint64_t)d->word[3] << 32, length, 1);
        if (at && model.sent_length + length <= sizeof model.sent) {
            memcpy(model.sent + model.sent_length, at, length);
            model.sent_length += length;
        }
        d->word[0] = command & ~RGE_DESC_OWN;
        model.descriptors_sent++;
        model.frames_sent += command & RGE_DESC_EOF ? 1 : 0;
        model.tx_at = command & RGE_DESC_EOR ? 0 : model.tx_at + 1;
        sent = true;
    }
    if (sent)
        raise_cause(RGE_ISR_TX_OK);
}

// The next receive descriptor the chip has, or null.
static struct rge_desc *receiving(void)
{
    if (!running(RGE_CMD_RXENB) || reg_get(RGE_PPSW, 1) & RGE_PPSW_RXDV_GATE || !model_link())
        return nullptr;
    struct rge_desc *d = ring_desc(RGE_RXDESC_LO, model.rx_at, 3);
    return d && d->word[7] & RGE_DESC_OWN ? d : nullptr;
}

static void received(struct rge_desc *d, uint32_t status)
{
    uint32_t end = d->word[7] & RGE_DESC_EOR;
    d->word[7] = status | end;
    model.rx_at = end ? 0 : model.rx_at + 1;
    raise_cause(RGE_ISR_RX_OK);
}

// A frame arrives, whole and good.
[[maybe_unused]] static bool arrives(const uint8_t *frame, uint32_t length)
{
    struct rge_desc *d = receiving();
    if (!d)
        return false;
    CHECK((d->word[7] & 0x3fff) >= length + 4);
    uint8_t *at = reach(d->word[4] | (uint64_t)d->word[5] << 32, length + 4, 2);
    if (at)
        memcpy(at, frame, length);
    received(d, RGE_DESC_RXSOF | RGE_DESC_RXEOF | (length + 4));
    return true;
}

// The next descriptor is handed back saying whatever the test likes.
[[maybe_unused]] static bool hands_back(uint32_t status)
{
    struct rge_desc *d = receiving();
    if (!d)
        return false;
    received(d, status & ~(RGE_DESC_OWN | RGE_DESC_EOR));
    return true;
}

static bool holds(uint64_t iova, uint64_t bytes)
{
    for (unsigned i = 0; i < 128; i++) {
        if (running(RGE_CMD_TXENB)) {
            const struct rge_desc *d = ring_desc(RGE_TXDESC_LO, i, 1);
            uint64_t at = d ? d->word[2] | (uint64_t)d->word[3] << 32 : 0;
            if (d && d->word[0] & RGE_DESC_OWN && at < iova + bytes &&
                iova < at + (d->word[0] & 0xffff))
                return true;
        }
        if (running(RGE_CMD_RXENB)) {
            const struct rge_desc *d = ring_desc(RGE_RXDESC_LO, i, 1);
            uint64_t at = d ? d->word[4] | (uint64_t)d->word[5] << 32 : 0;
            if (d && d->word[7] & RGE_DESC_OWN && at < iova + bytes && iova < at + RGE_RX_BYTES)
                return true;
        }
    }
    return false;
}

// ---- the PHY's and the MAC's own spaces ----

static uint16_t mac_get(uint16_t reg)
{
    if (reg >= 0xf800 && reg < 0xfa00)
        return model.mcu[model.mac_space[0xe446 / 2] & 3][(reg - 0xf800) / 2];
    return model.mac_space[reg / 2];
}

static void mac_set(uint16_t reg, uint16_t v)
{
    if (reg >= 0xf800 && reg < 0xfa00) {
        unsigned page = model.mac_space[0xe446 / 2] & 3;
        model.mcu[page][(reg - 0xf800) / 2] = v;
        if (page != 2) {
            model.mac_code_writes++;
            model.mac_code_at = ++model.seq;
        }
    } else {
        model.mac_space[reg / 2] = v;
    }
}

static uint16_t phy_get(uint16_t reg)
{
    switch (reg) {
    case 0xa420:
        return 3; // powered and ready
    case 0xa438:
        return model.ext[model.ext[0]];
    case 0xb800:
        return model.phy_space[0xb820 / 2] & 0x10 ? 0x40 : 0;
    default:
        return model.phy_space[reg / 2];
    }
}

static void phy_set(uint16_t reg, uint16_t v)
{
    // The RAM code, seen as its table written in order while patching.
    unsigned next = model.phy_code_writes;
    if (next < rge_phy_code_count && reg == rge_phy_code[2 * next] &&
        v == rge_phy_code[2 * next + 1]) {
        model.phy_code_writes++;
        model.phy_code_at = ++model.seq;
    }
    if (reg == 0xa436) {
        model.ext[0] = v; // the window's address
    } else if (reg == 0xa438) {
        model.ext[model.ext[0]] = v;
    } else if (reg == 0xa400 && v & 0x8200) { // reset, or autonegotiate again
        model.renegotiations++;
        ++model.seq;
        if (!model.phy_reset_at)
            model.phy_reset_at = model.seq; // the first
        bool was = model_link();
        model.up = false;
        model.phy_space[reg / 2] = v & ~0x8200u;
        if (was)
            raise_cause(RGE_ISR_LINKCHG);
    } else {
        model.phy_space[reg / 2] = v;
    }
}

// ---- the registers ----

static uint32_t model_read(void *ctx, uint32_t reg, unsigned width)
{
    (void)ctx;
    CHECK(reg + width <= RGE_REGISTERS && !(reg % width));
    if (model.gone)
        return UINT32_MAX >> (32 - 8 * width);
    switch (reg) {
    case RGE_TXCFG:
        return (reg_get(reg, width) & ~RGE_TXCFG_HWREV) | model.hwrev;
    case RGE_MCUCMD:
        return reg_get(reg, 1) | RGE_MCUCMD_EMPTY;
    case RGE_IM:
        return 0x0103;
    case RGE_TWICMD:
        return 0x0200;
    case RGE_PHYSTAT:
        return model_link() ? 0x0013 : 0;
    case RGE_MACOCP:
        return model.mac_read;
    case RGE_PHYOCP:
        return model.phy_read;
    default:
        return reg_get(reg, width);
    }
}

static void model_write(void *ctx, uint32_t reg, unsigned width, uint32_t v)
{
    (void)ctx;
    CHECK(reg + width <= RGE_REGISTERS && !(reg % width));
    if (model.gone)
        return;
    switch (reg) {
    case RGE_CMD:
        if (v & RGE_CMD_RESET) {
            model.resets++;
            model.last_reset = ++model.seq;
            if (!model.first_reset)
                model.first_reset = model.seq;
            if (!(reg_get(RGE_PPSW, 1) & RGE_PPSW_RXDV_GATE))
                model.ungated_resets++;
            if (model.stuck) {
                reg_set(reg, 1, v);
                return;
            }
            // It forgets where it was in its rings.
            model.rx_at = model.tx_at = 0;
            reg_set(RGE_ISR, 4, 0);
            reg_set(reg, 1, 0);
            return;
        }
        if (v & (RGE_CMD_TXENB | RGE_CMD_RXENB) && !running(RGE_CMD_TXENB | RGE_CMD_RXENB))
            model.enabled_at = ++model.seq;
        reg_set(reg, 1, v);
        return;
    case RGE_ISR:
        reg_set(reg, 4, reg_get(reg, 4) & ~v);
        return;
    case RGE_IMR:
        if (v && !reg_get(reg, 4))
            model.unmasked_at = ++model.seq;
        break;
    case RGE_RXDESC_LO:
    case RGE_RXDESC_HI:
    case RGE_TXDESC_LO:
    case RGE_TXDESC_HI:
        model.ring_address_at = ++model.seq;
        if (running(RGE_CMD_TXENB | RGE_CMD_RXENB))
            model.violations++;
        break;
    case RGE_PPSW:
        if (reg_get(reg, 1) & RGE_PPSW_RXDV_GATE && !(v & RGE_PPSW_RXDV_GATE))
            model.gate_opened_at = ++model.seq;
        break;
    case RGE_TXSTART:
        model_transmit();
        return;
    case RGE_CSIAR:
        if (v & 0x80000000u) {
            model.csi[(v & 0xfff) / 4] = reg_get(RGE_CSIDR, 4);
            reg_set(reg, 4, v & ~0x80000000u);
        } else {
            reg_set(RGE_CSIDR, 4, model.csi[(v & 0xfff) / 4]);
            reg_set(reg, 4, v | 0x80000000u);
        }
        return;
    case RGE_MACOCP: {
        uint16_t at = (uint16_t)((v >> 16 & 0x7fff) * 2);
        if (v & 0x80000000u)
            mac_set(at, (uint16_t)v);
        else
            model.mac_read = mac_get(at);
        return;
    }
    case RGE_PHYOCP: {
        uint16_t at = (uint16_t)((v >> 16 & 0x7fff) * 2);
        if (v & 0x80000000u) {
            phy_set(at, (uint16_t)v);
            model.phy_read = v & ~0x80000000u; // not busy
        } else {
            model.phy_read = 0x80000000u | phy_get(at);
        }
        return;
    }
    default:
        break;
    }
    reg_set(reg, width, v);
}

static void model_sleep(void *ctx, uint32_t us)
{
    (void)ctx;
    drv_sleep_us(us);
}

bool rge_map(struct rge_hw *hw, struct drv *d)
{
    (void)d;
    *hw = (struct rge_hw){model_read, model_write, model_sleep, nullptr};
    return true;
}

// The chip as the power comes on: nothing of Realtek's code, a cable in.
static void power_on(void)
{
    memset(&model, 0, sizeof model);
    model.hwrev = RGE_HWREV_8126_2;
    model.wire = true;
    reg_set(RGE_ADDR0, 4, MODEL_MAC_LOW);
    reg_set(RGE_ADDR1, 2, MODEL_MAC_HIGH);
}

// What has been seen, forgotten: for the next instance.
[[maybe_unused]] static void forget(void)
{
    model.seq = model.first_reset = model.last_reset = model.ring_address_at = model.enabled_at = 0;
    model.gate_opened_at = model.mac_code_at = model.phy_code_at = model.unmasked_at = 0;
    model.phy_reset_at = 0;
    model.resets = model.ungated_resets = model.renegotiations = 0;
    model.mac_code_writes = model.phy_code_writes = 0;
}
