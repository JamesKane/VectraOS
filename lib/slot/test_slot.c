// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <rt/test.h>
#include <sha256/sha256.h>
#include <slot/slot.h>
#include "le.h"

static struct slot_record committed(enum slot_id s)
{
    return (struct slot_record){
        .seq = 1, .active = s, .good = s, .state = SLOT_COMMITTED, .other = SLOT_NO_OTHER};
}

// One start of the machine: the loader's loop. `bad` slots fail to verify.
static enum slot_id start(struct slot_world *w, unsigned bad, bool *trial)
{
    w->broken = 0;
    for (int round = 0; round < 6; round++) {
        struct slot_plan p = slot_choose(w);
        if (p.slot == SLOT_NONE)
            return SLOT_NONE;
        if (p.write && !w->unwritable) {
            p.record.seq = w->record.seq + 1;
            w->record = p.record;
        }
        if (bad & (1u << p.slot)) {
            if (slot_give_up(w, p.slot))
                w->record.seq++;
            continue;
        }
        *trial = p.trial;
        return p.slot;
    }
    CHECK(!"the loader did not settle");
    return SLOT_NONE;
}

static void test_record_bytes(void)
{
    struct slot_record r = {.seq = 0x1122334455667788,
                            .active = SLOT_B,
                            .good = SLOT_A,
                            .state = SLOT_TRIAL,
                            .tries = 3,
                            .spare = false,
                            .mode = SLOT_AUTO,
                            .other = 7};
    uint8_t sector[SLOT_SECTOR], other[SLOT_SECTOR];
    struct slot_record got;
    slot_record_encode(&r, sector);
    CHECK(slot_record_decode(sector, sizeof sector, &got));
    CHECK(got.seq == r.seq && got.active == SLOT_B && got.good == SLOT_A &&
          got.state == SLOT_TRIAL && got.tries == 3 && got.mode == SLOT_AUTO && got.other == 7);

    // Any one damaged byte of the record is noticed.
    for (size_t i = 0; i < SLOT_RECORD_SIZE; i++) {
        sector[i] ^= 0x10;
        CHECK(!slot_record_decode(sector, sizeof sector, &got));
        sector[i] ^= 0x10;
    }
    CHECK(!slot_record_decode(sector, SLOT_RECORD_SIZE - 1, &got));

    // The newer valid copy wins and the other is written next. A torn write
    // leaves the older one in force.
    unsigned older;
    r.seq = 10;
    slot_record_encode(&r, sector);
    r.seq = 11;
    r.tries = 2;
    slot_record_encode(&r, other);
    CHECK(slot_record_read(sector, sizeof sector, other, sizeof other, &got, &older));
    CHECK(got.seq == 11 && older == 0);
    CHECK(slot_record_read(other, sizeof other, sector, sizeof sector, &got, &older));
    CHECK(got.seq == 11 && older == 1);
    other[12] ^= 1;
    CHECK(slot_record_read(sector, sizeof sector, other, sizeof other, &got, &older));
    CHECK(got.seq == 10 && older == 1);
    CHECK(slot_record_read(nullptr, 0, sector, sizeof sector, &got, &older));
    CHECK(older == 0);
    CHECK(!slot_record_read(nullptr, 0, other, sizeof other, &got, &older));
}

static void test_no_record(void)
{
    struct slot_world w = {.build = {5, 9}};
    bool trial;
    CHECK(start(&w, 0, &trial) == SLOT_B && !trial);
    CHECK(start(&w, 1u << SLOT_B, &trial) == SLOT_A);
    CHECK(start(&w, 3, &trial) == SLOT_NONE);
}

static void test_committed(void)
{
    struct slot_world w = {.have_record = true, .record = committed(SLOT_A)};
    bool trial;
    CHECK(start(&w, 0, &trial) == SLOT_A && !trial);
    CHECK(w.record.seq == 1); // nothing to write
    CHECK(start(&w, 1u << SLOT_A, &trial) == SLOT_B);
    CHECK(w.record.active == SLOT_B && w.record.good == SLOT_B && w.record.state == SLOT_FAILED);
    CHECK(start(&w, 0, &trial) == SLOT_B);
}

static struct slot_world trial_of_b(unsigned tries)
{
    struct slot_world w = {.have_record = true, .record = committed(SLOT_A)};
    CHECK(slot_stage(&w.record, SLOT_B, tries, SLOT_CONFIRMED) == SLOT_OK);
    return w;
}

static void test_trial(void)
{
    bool trial;

    // Every try is counted, then the good slot is back.
    struct slot_world w = trial_of_b(3);
    for (unsigned i = 0; i < 3; i++) {
        CHECK(start(&w, 0, &trial) == SLOT_B && trial);
        CHECK(w.record.tries == 2 - i);
    }
    CHECK(start(&w, 0, &trial) == SLOT_A && !trial);
    CHECK(w.record.state == SLOT_FAILED && w.record.active == SLOT_A && !w.record.spare);

    // A trial that does not verify falls back at once.
    w = trial_of_b(3);
    CHECK(start(&w, 1u << SLOT_B, &trial) == SLOT_A && !trial);
    CHECK(w.record.state == SLOT_FAILED && w.record.active == SLOT_A);

    // A boot stage that returns: the record is marked failed.
    w = trial_of_b(3);
    struct slot_plan p = slot_choose(&w);
    CHECK(p.slot == SLOT_B && p.trial && p.write);
    w.record = p.record;
    CHECK(slot_give_up(&w, SLOT_B));
    CHECK(w.record.state == SLOT_FAILED);
    p = slot_choose(&w);
    CHECK(p.slot == SLOT_A && !p.trial);

    // A try that cannot be counted is not started.
    w = trial_of_b(3);
    w.unwritable = true;
    CHECK(start(&w, 0, &trial) == SLOT_A && !trial);
    CHECK(w.record.tries == 3);

    // Neither slot: nothing to start, and no loop.
    w = trial_of_b(3);
    CHECK(start(&w, 3, &trial) == SLOT_NONE);
}

static void test_operations(void)
{
    struct slot_record r = committed(SLOT_A);
    enum slot_id target;
    CHECK(slot_inactive(&r, SLOT_A, &target) == SLOT_OK && target == SLOT_B);
    CHECK(slot_rollback(&r, SLOT_A) == SLOT_NO_SPARE);
    CHECK(slot_commit(&r, SLOT_A) == SLOT_NOT_A_TRIAL);
    CHECK(slot_stage(&r, SLOT_B, 0, SLOT_AUTO) == SLOT_BAD_TRIES);
    CHECK(slot_stage(&r, SLOT_B, 10, SLOT_AUTO) == SLOT_BAD_TRIES);

    // Staged, then cancelled.
    CHECK(slot_stage(&r, SLOT_B, 3, SLOT_AUTO) == SLOT_OK);
    CHECK(slot_commit(&r, SLOT_A) == SLOT_NOT_RUNNING);
    CHECK(slot_rollback(&r, SLOT_A) == SLOT_OK);
    CHECK(r.active == SLOT_A && r.state == SLOT_COMMITTED);

    // Staged, running, committed: the previous system is the spare, and
    // rolling back to it can be undone.
    CHECK(slot_stage(&r, SLOT_B, 3, SLOT_AUTO) == SLOT_OK);
    CHECK(slot_inactive(&r, SLOT_B, &target) == SLOT_TRIAL_RUNNING);
    CHECK(slot_commit(&r, SLOT_B) == SLOT_OK);
    CHECK(r.good == SLOT_B && r.spare);
    CHECK(slot_rollback(&r, SLOT_B) == SLOT_OK && r.active == SLOT_A && r.good == SLOT_A);
    CHECK(slot_rollback(&r, SLOT_B) == SLOT_OK && r.active == SLOT_B);

    // Writing the other slot gives up the spare.
    CHECK(slot_writing(&r, SLOT_B) == SLOT_OK && !r.spare);
    CHECK(slot_rollback(&r, SLOT_B) == SLOT_NO_SPARE);

    // Overwriting a staged trial cancels it.
    r = committed(SLOT_A);
    CHECK(slot_stage(&r, SLOT_B, 3, SLOT_AUTO) == SLOT_OK);
    CHECK(slot_writing(&r, SLOT_A) == SLOT_OK);
    CHECK(r.active == SLOT_A && r.state == SLOT_COMMITTED);

    // A running trial is failed by rollback.
    r = committed(SLOT_A);
    CHECK(slot_stage(&r, SLOT_B, 3, SLOT_AUTO) == SLOT_OK);
    CHECK(slot_rollback(&r, SLOT_B) == SLOT_OK && r.active == SLOT_A && r.state == SLOT_FAILED);
}

static void test_manifest(void)
{
    static const char data[] = "the kernel";
    struct manifest m = {.arch = MANIFEST_ARM64, .build = 42, .commit = "22efbd5", .count = 1};
    memcpy(m.file[0].name, "kernel.elf", 11);
    m.file[0].size = sizeof data;
    struct sha256 s;
    sha256_init(&s);
    sha256_update(&s, data, sizeof data);
    sha256_final(&s, m.file[0].sha256);

    uint8_t bytes[MANIFEST_SIZE_MAX];
    size_t n = manifest_encode(&m, bytes, sizeof bytes);
    CHECK(n == 64 + 64 + 4);
    struct manifest got;
    CHECK(manifest_decode(bytes, n, &got));
    CHECK(got.arch == MANIFEST_ARM64 && got.build == 42 && got.count == 1);
    const struct manifest_file *f = manifest_find(&got, "kernel.elf");
    CHECK(f && manifest_check(f, data, sizeof data));
    CHECK(f && !manifest_check(f, data, sizeof data - 1));
    CHECK(f && !manifest_check(f, "the kernem", sizeof data));
    CHECK(!manifest_find(&got, "bootfs.img"));
    CHECK(!manifest_find(&got, "kernel.el"));

    for (size_t i = 0; i < n; i++) {
        bytes[i] ^= 1;
        CHECK(!manifest_decode(bytes, n, &got));
        bytes[i] ^= 1;
    }
    CHECK(!manifest_decode(bytes, n - 1, &got));

    // Names that differ only past their NUL are one name.
    struct manifest twins = m;
    twins.count = 2;
    twins.file[1] = twins.file[0];
    memcpy(twins.file[0].name, "a", 2);
    memcpy(twins.file[1].name, "b", 2);
    static uint8_t two[MANIFEST_SIZE_MAX];
    size_t size = manifest_encode(&twins, two, sizeof two);
    CHECK(size == 64 + 2 * 64 + 4 && manifest_decode(two, size, &got));
    two[64 + 64] = 'a';     // the second name: "a", as the first
    two[64 + 64 + 2] = 'y'; // and something past its NUL
    uint32_t crc = slot_crc32(two, size - 4);
    for (int i = 0; i < 4; i++)
        two[size - 4 + i] = (uint8_t)(crc >> (8 * i));
    CHECK(!manifest_decode(two, size, &got));

    // A file of fixed size: what follows the manifest is not read, zeros or not.
    static uint8_t padded[4096];
    for (int fill = 0; fill < 2; fill++) {
        memset(padded, fill ? 0xA5 : 0, sizeof padded);
        memcpy(padded, bytes, n);
        CHECK(manifest_decode(padded, sizeof padded, &got) && got.count == 1 && got.build == 42);
        CHECK(manifest_decode(padded, n + 1, &got));
    }
    // A size field past what was read, short of the header, or not the count's.
    static const uint32_t sizes[] = {0, 67, 64 + 4, 64 + 64 + 3, 64 + 64 + 5, 4097, UINT32_MAX};
    for (size_t i = 0; i < sizeof sizes / sizeof *sizes; i++) {
        put32(padded + 8, sizes[i]);
        put32(padded + 64 + 64, slot_crc32(padded, 64 + 64));
        CHECK(!manifest_decode(padded, sizeof padded, &got));
    }
    CHECK(manifest_encode(&m, bytes, n - 1) == 0);
}

// A GPT of 512-byte blocks: a header at block 1 and entries at block 2.
static void make_gpt(uint8_t header[SLOT_SECTOR], uint8_t table[4 * 128], uint64_t first,
                     uint64_t last)
{
    static const uint8_t type[16] = SLOT_PART_TYPE;
    memset(header, 0, SLOT_SECTOR);
    memset(table, 0, 4 * 128);
    table[0] = 0x28; // the ESP first
    put64(table + 32, 40);
    memcpy(table + 128, type, 16);
    put64(table + 128 + 32, first);
    put64(table + 128 + 40, last);
    memcpy(header, "EFI PART", 8);
    put32(header + 12, 92);
    put64(header + 24, 1);
    put64(header + 40, 34);
    put64(header + 48, 100000);
    put64(header + 72, 2);
    put32(header + 80, 4);
    put32(header + 84, 128);
    put32(header + 88, slot_crc32(table, 4 * 128));
    put32(header + 16, slot_crc32(header, 92));
}

static void test_record_partition(void)
{
    uint8_t header[SLOT_SECTOR], table[4 * 128];
    struct slot_gpt g;
    uint64_t copy[2];
    make_gpt(header, table, 2048, 4095);
    CHECK(slot_gpt_header(header, 512, 1, 100033, &g) && slot_gpt_blocks(&g, 512) == 1);
    CHECK(slot_gpt_find(&g, table, 512, 40, copy) == SLOT_GPT_FOUND);
    CHECK(copy[0] == 2048 && copy[1] == 2048 + 1024);
    // Another disk's table, left behind: the loader's partition is not in it.
    CHECK(slot_gpt_find(&g, table, 512, 2048 + 1, copy) == SLOT_GPT_NONE);
    CHECK(!slot_gpt_header(header, 512, 2, 100033, &g)); // not where it says it is
    CHECK(!slot_gpt_header(header, 512, 1, 99999, &g));  // usable past the disk
    for (size_t i = 0; i < 92; i++) {
        header[i] ^= 1;
        CHECK(!slot_gpt_header(header, 512, 1, 100033, &g));
        header[i] ^= 1;
    }
    CHECK(slot_gpt_header(header, 512, 1, 100033, &g));
    table[200] ^= 1;
    CHECK(slot_gpt_find(&g, table, 512, 40, copy) == SLOT_GPT_DAMAGED);

    // Too small, reversed, or outside the usable blocks.
    static const uint64_t bad[][2] = {{2048, 4094}, {4095, 2048}, {33, 4095}, {99000, 100001}};
    for (size_t i = 0; i < 4; i++) {
        make_gpt(header, table, bad[i][0], bad[i][1]);
        CHECK(slot_gpt_header(header, 512, 1, 100033, &g));
        CHECK(slot_gpt_find(&g, table, 512, 40, copy) == SLOT_GPT_NONE);
    }

    // Usable blocks that take in the header or the array.
    make_gpt(header, table, 2048, 4095);
    put64(header + 40, 2);
    memset(header + 16, 0, 4);
    put32(header + 16, slot_crc32(header, 92));
    CHECK(!slot_gpt_header(header, 512, 1, 100033, &g));
}

static void test_envelope(void)
{
    static const char body[] = "names and keys";
    uint8_t copy[2][128];
    struct slot_envelope got;
    struct slot_envelope_pair pair;

    // A new pair is empty, and its first write goes to copy 0.
    memset(copy, 0, sizeof copy);
    slot_envelope_pick(copy[0], 128, copy[1], 128, &pair);
    CHECK(pair.empty && pair.target == 0 && pair.next_seq == 1 && !pair.current.body);

    size_t n = slot_envelope_encode(7, body, sizeof body, copy[0], 128);
    CHECK(n == SLOT_ENVELOPE_HEADER + sizeof body);
    CHECK(memcmp(copy[0], "VXNF\1\0\0\0", 8) == 0 && copy[0][127] == 0);
    CHECK(get64(copy[0] + 8) == 7 && get32(copy[0] + 16) == sizeof body);
    // The CRC is of the header before it and the body.
    uint8_t flat[20 + sizeof body];
    memcpy(flat, copy[0], 20);
    memcpy(flat + 20, body, sizeof body);
    CHECK(get32(copy[0] + 20) == slot_crc32(flat, sizeof flat));
    CHECK(slot_envelope_decode(copy[0], 128, &got));
    CHECK(got.seq == 7 && got.length == sizeof body && memcmp(got.body, body, got.length) == 0);

    // Any one damaged byte of the header or body is noticed; the tail is not read.
    for (size_t i = 0; i < n; i++) {
        copy[0][i] ^= 0x40;
        CHECK(!slot_envelope_decode(copy[0], 128, &got));
        copy[0][i] ^= 0x40;
    }
    copy[0][n] ^= 1;
    CHECK(slot_envelope_decode(copy[0], 128, &got));
    CHECK(slot_envelope_decode(copy[0], n, &got));
    CHECK(!slot_envelope_decode(copy[0], n - 1, &got));
    CHECK(!slot_envelope_decode(copy[0], SLOT_ENVELOPE_HEADER - 1, &got));
    put32(copy[0] + 16, UINT32_MAX);
    CHECK(!slot_envelope_decode(copy[0], 128, &got));

    // The newer copy wins and the other is written; a torn write leaves the
    // older in force, and is written again.
    slot_envelope_encode(7, body, sizeof body, copy[0], 128);
    slot_envelope_encode(8, body, 3, copy[1], 128);
    slot_envelope_pick(copy[0], 128, copy[1], 128, &pair);
    CHECK(!pair.empty && pair.current.seq == 8 && pair.current.length == 3 && pair.target == 0 &&
          pair.next_seq == 9);
    slot_envelope_pick(copy[1], 128, copy[0], 128, &pair);
    CHECK(pair.current.seq == 8 && pair.target == 1);
    copy[1][SLOT_ENVELOPE_HEADER] ^= 1;
    slot_envelope_pick(copy[0], 128, copy[1], 128, &pair);
    CHECK(pair.current.seq == 7 && pair.target == 1 && pair.next_seq == 8);
    slot_envelope_pick(nullptr, 0, copy[0], 128, &pair);
    CHECK(pair.current.seq == 7 && pair.target == 0);

    // An empty body, a body that just fits, and one that does not.
    CHECK(slot_envelope_encode(1, nullptr, 0, copy[0], 128) == SLOT_ENVELOPE_HEADER);
    CHECK(slot_envelope_decode(copy[0], 128, &got) && got.length == 0);
    static const uint8_t big[128];
    CHECK(slot_envelope_encode(1, big, 128 - SLOT_ENVELOPE_HEADER, copy[0], 128) == 128);
    CHECK(slot_envelope_encode(1, big, 128 - SLOT_ENVELOPE_HEADER + 1, copy[0], 128) == 0);
    CHECK(slot_envelope_encode(1, big, 0, copy[0], SLOT_ENVELOPE_HEADER - 1) == 0);

    // Damage at random: never a body outside what was given.
    uint64_t state = 1;
    for (int i = 0; i < 100000; i++) {
        static uint8_t one[64];
        slot_envelope_encode((uint64_t)i, body, sizeof body, one, sizeof one);
        state = state * 6364136223846793005u + 1442695040888963407u;
        one[(state >> 32) % SLOT_ENVELOPE_HEADER] = (uint8_t)(state >> 24);
        size_t given = (state >> 40) % (sizeof one + 1);
        if (slot_envelope_decode(one, given, &got))
            CHECK(got.body + got.length <= one + given);
    }
}

int main(void)
{
    test_envelope();
    test_record_bytes();
    test_no_record();
    test_committed();
    test_trial();
    test_operations();
    test_manifest();
    test_record_partition();
    return TEST_RESULT();
}
