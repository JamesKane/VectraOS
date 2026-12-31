// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <slot/slot.h>

#include "le.h"

#define RECORD_MAGIC 0x4C535856 // "VXSL"
#define RECORD_VERSION 1
#define RECORD_CRC_AT 28

uint32_t slot_crc32(const void *data, size_t n)
{
    return slot_crc32_more(0, data, n);
}

uint32_t slot_crc32_more(uint32_t before, const void *data, size_t n)
{
    const uint8_t *p = data;
    uint32_t crc = ~before;
    for (size_t i = 0; i < n; i++) {
        crc ^= p[i];
        for (int bit = 0; bit < 8; bit++)
            crc = (crc >> 1) ^ (0xEDB88320 & -(crc & 1));
    }
    return ~crc;
}

bool slot_record_decode(const uint8_t *b, size_t n, struct slot_record *out)
{
    if (!b || n < SLOT_RECORD_SIZE)
        return false;
    if (get32(b) != RECORD_MAGIC || get16(b + 4) != RECORD_VERSION ||
        get16(b + 6) != SLOT_RECORD_SIZE ||
        get32(b + RECORD_CRC_AT) != slot_crc32(b, RECORD_CRC_AT))
        return false;
    if (b[16] > SLOT_B || b[17] > SLOT_B || b[18] > SLOT_FAILED || b[19] > 9 || b[20] > 1 ||
        b[21] > SLOT_MANUAL || get32(b + 24) != 0)
        return false;
    *out = (struct slot_record){
        .seq = get64(b + 8),
        .active = (enum slot_id)b[16],
        .good = (enum slot_id)b[17],
        .state = (enum slot_state)b[18],
        .tries = b[19],
        .spare = b[20],
        .mode = (enum slot_mode)b[21],
        .other = get16(b + 22),
    };
    return true;
}

void slot_record_encode(const struct slot_record *r, uint8_t out[SLOT_SECTOR])
{
    memset(out, 0, SLOT_SECTOR);
    put32(out, RECORD_MAGIC);
    put16(out + 4, RECORD_VERSION);
    put16(out + 6, SLOT_RECORD_SIZE);
    put64(out + 8, r->seq);
    out[16] = (uint8_t)r->active;
    out[17] = (uint8_t)r->good;
    out[18] = (uint8_t)r->state;
    out[19] = r->tries;
    out[20] = r->spare;
    out[21] = (uint8_t)r->mode;
    put16(out + 22, r->other);
    put32(out + RECORD_CRC_AT, slot_crc32(out, RECORD_CRC_AT));
}

bool slot_record_read(const uint8_t *copy0, size_t n0, const uint8_t *copy1, size_t n1,
                      struct slot_record *out, unsigned *older)
{
    struct slot_record a, b;
    bool have_a = slot_record_decode(copy0, n0, &a);
    bool have_b = slot_record_decode(copy1, n1, &b);
    bool pick_b = have_b && (!have_a || b.seq > a.seq);
    *older = pick_b || !have_a ? 0 : 1;
    if (!have_a && !have_b)
        return false;
    *out = pick_b ? b : a;
    return true;
}

static enum slot_id other_slot(enum slot_id s)
{
    return s == SLOT_A ? SLOT_B : SLOT_A;
}

static bool whole(const struct slot_world *w, enum slot_id s)
{
    return !(w->broken & (1u << s));
}

// The newest slot that has not been given up.
static enum slot_id newest(const struct slot_world *w)
{
    bool a = whole(w, SLOT_A), b = whole(w, SLOT_B);
    if (a && b)
        return w->build[SLOT_B] > w->build[SLOT_A] ? SLOT_B : SLOT_A;
    return a ? SLOT_A : b ? SLOT_B : SLOT_NONE;
}

// Both slots' states collapse onto `s`, which is what now works.
static void fall_back(struct slot_record *r, enum slot_id s)
{
    r->active = s;
    r->good = s;
    r->state = SLOT_FAILED;
    r->tries = 0;
    r->spare = false;
}

struct slot_plan slot_choose(const struct slot_world *w)
{
    struct slot_plan p = {.slot = SLOT_NONE, .record = w->record};
    if (!w->have_record) {
        p.slot = newest(w);
        return p;
    }
    const struct slot_record *r = &w->record;

    if (r->state == SLOT_TRIAL) {
        if (r->tries > 0 && whole(w, r->active)) {
            if (!w->unwritable) {
                p.slot = r->active;
                p.trial = true;
                p.write = true;
                p.record.tries = (uint8_t)(r->tries - 1);
                return p;
            }
            // A try that cannot be counted is not started.
        }
        enum slot_id s = whole(w, r->good) ? r->good : newest(w);
        if (s == r->active && !whole(w, r->good))
            s = whole(w, s) ? s : SLOT_NONE;
        p.slot = s;
        if (s != SLOT_NONE && !w->unwritable) {
            fall_back(&p.record, s);
            p.write = true;
        }
        return p;
    }

    if (whole(w, r->active)) {
        p.slot = r->active;
        return p;
    }
    enum slot_id s = other_slot(r->active);
    if (!whole(w, s))
        return p;
    p.slot = s;
    if (!w->unwritable) {
        fall_back(&p.record, s);
        p.write = true;
    }
    return p;
}

bool slot_give_up(struct slot_world *w, enum slot_id slot)
{
    w->broken |= 1u << slot;
    if (!w->have_record || w->unwritable || w->record.state != SLOT_TRIAL ||
        w->record.active != slot)
        return false;
    enum slot_id good = whole(w, w->record.good) ? w->record.good : newest(w);
    if (good == SLOT_NONE)
        return false;
    fall_back(&w->record, good);
    return true;
}

enum slot_error slot_inactive(const struct slot_record *r, enum slot_id running, enum slot_id *out)
{
    if (r->state == SLOT_TRIAL && r->active == running)
        return SLOT_TRIAL_RUNNING;
    *out = other_slot(running);
    return SLOT_OK;
}

enum slot_error slot_writing(struct slot_record *r, enum slot_id running)
{
    enum slot_id target;
    enum slot_error e = slot_inactive(r, running, &target);
    if (e != SLOT_OK)
        return e;
    r->spare = false;
    // A staged trial of the slot about to be overwritten is cancelled.
    if (r->active == target) {
        r->active = running;
        r->good = running;
        r->state = SLOT_COMMITTED;
        r->tries = 0;
    }
    return SLOT_OK;
}

enum slot_error slot_stage(struct slot_record *r, enum slot_id written, unsigned tries,
                           enum slot_mode mode)
{
    if (tries < 1 || tries > 9)
        return SLOT_BAD_TRIES;
    r->active = written;
    r->good = other_slot(written);
    r->state = SLOT_TRIAL;
    r->tries = (uint8_t)tries;
    r->mode = mode;
    r->spare = false;
    return SLOT_OK;
}

enum slot_error slot_commit(struct slot_record *r, enum slot_id running)
{
    if (r->state != SLOT_TRIAL)
        return SLOT_NOT_A_TRIAL;
    if (r->active != running)
        return SLOT_NOT_RUNNING;
    r->good = running;
    r->state = SLOT_COMMITTED;
    r->tries = 0;
    r->spare = true;
    return SLOT_OK;
}

enum slot_error slot_rollback(struct slot_record *r, enum slot_id running)
{
    if (r->state == SLOT_TRIAL) {
        if (r->active == running) { // running trial: the good slot is next
            r->active = r->good;
            r->state = SLOT_FAILED;
        } else { // staged: cancel
            r->active = r->good;
            r->state = SLOT_COMMITTED;
        }
        r->tries = 0;
        r->spare = false;
        return SLOT_OK;
    }
    if (!r->spare)
        return SLOT_NO_SPARE;
    r->active = other_slot(r->good);
    r->good = r->active;
    r->state = SLOT_COMMITTED;
    return SLOT_OK;
}
