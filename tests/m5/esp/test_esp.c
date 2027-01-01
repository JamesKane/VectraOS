// SPDX-License-Identifier: BSD-2-Clause
// lib/espcore: the refusals of M05-3 §3, and the tables of §3.5 and §4.1 held at
// every power cut, also across restarts of the service; then each mutation of
// §7, which must break them.
#include <rt/test.h>
#include <slot/slot.h>

#include "model.h"

static const uint8_t partition_zero[16];

// ---- the disk ----

#define ON_A                                                                                       \
    (struct slot_record)                                                                           \
    {                                                                                              \
        .seq = 2, .active = SLOT_A, .good = SLOT_A, .state = SLOT_COMMITTED, .spare = true,        \
        .mode = SLOT_CONFIRMED, .other = SLOT_NO_OTHER                                             \
    }

static const char *const names[4] = {"boot.efi", "kernel.elf", "bootfs.img", "cmdline"};
static const size_t capacity[5] = {2048, 4096, 5120, 512, 2048};
static const size_t old_size[4] = {1200, 3000, 4000, 20};
static const size_t new_size[4] = {1500, 2500, 5000, 30};

static uint8_t new_data[4][5120];
static uint8_t new_loader[3000], old_loader[2500];
static struct esp_place place;
static uint8_t partition[16];
static struct fat32_map map; // of the base image

static void fill(uint8_t *at, size_t n, unsigned salt)
{
    for (size_t i = 0; i < n; i++)
        at[i] = (uint8_t)(salt * 41 + i * 13 + (i >> 8));
}

static void sha(const void *data, size_t n, uint8_t out[32])
{
    struct sha256 h;
    sha256_init(&h);
    sha256_update(&h, data, n);
    sha256_final(&h, out);
}

static bool base_read(void *ctx, uint64_t block, uint32_t count, void *out)
{
    const struct overlay *o = ctx;
    if (block >= DISK_BLOCKS || count > DISK_BLOCKS - block)
        return false;
    for (uint32_t i = 0; i < count; i++)
        memcpy((uint8_t *)out + (size_t)i * BS, overlay_at(o, block + i), BS);
    return true;
}

static void make_disk(void)
{
    static struct image_file files[32];
    size_t n = 0;
    static uint8_t data[2][4][5120];
    static uint8_t manifest[2][MANIFEST_SIZE_MAX];
    static char paths[2][5][32];
    for (unsigned s = 0; s < 2; s++) {
        static struct manifest m;
        m = (struct manifest){.arch = MANIFEST_ARM64, .build = 10 - s, .count = 4};
        for (unsigned i = 0; i < 4; i++) {
            fill(data[s][i], old_size[i], 10 * s + i + 1);
            strcpy(m.file[i].name, names[i]);
            m.file[i].size = old_size[i];
            sha(data[s][i], old_size[i], m.file[i].sha256);
        }
        size_t size = manifest_encode(&m, manifest[s], sizeof manifest[s]);
        for (unsigned i = 0; i < 5; i++) {
            snprintf(paths[s][i], 32, "vectra/%c/%s", 'a' + (int)s, i < 4 ? names[i] : "manifest");
            files[n++] = (struct image_file){.path = paths[s][i],
                                             .data = i < 4 ? data[s][i] : manifest[s],
                                             .size = i < 4 ? old_size[i] : size,
                                             .capacity = capacity[i]};
        }
    }
    for (unsigned i = 0; i < 4; i++)
        fill(new_data[i], new_size[i], 100 + i);
    fill(old_loader, sizeof old_loader, 200);
    fill(new_loader, sizeof new_loader, 201);
    files[n++] = (struct image_file){.path = "EFI/vectra/BOOTAA64.EFI",
                                     .data = old_loader,
                                     .size = sizeof old_loader,
                                     .capacity = 4096,
                                     .together = true};
    files[n++] =
        (struct image_file){.path = "EFI/vectra/LOADER.OLD", .capacity = 4096, .together = true};
    files[n++] =
        (struct image_file){.path = "EFI/vectra/LOADER.NEW", .capacity = 4096, .together = true};
    static const char *const pairs[12] = {
        "vectra/node/key.0",     "vectra/node/key.1",       "vectra/node/trust.0",
        "vectra/node/trust.1",   "vectra/node/net.0",       "vectra/node/net.1",
        "vectra/store/grants.0", "vectra/store/grants.1",   "vectra/store/lock.0",
        "vectra/store/lock.1",   "vectra/store/installs.0", "vectra/store/installs.1",
    };
    for (unsigned i = 0; i < 12; i++)
        files[n++] = (struct image_file){.path = pairs[i], .capacity = 2048};

    static uint8_t record[2][SLOT_SECTOR];
    struct slot_record r = ON_A;
    r.seq = 1;
    slot_record_encode(&r, record[0]);
    r.seq = 2;
    slot_record_encode(&r, record[1]);
    base = malloc(IMAGE_SIZE);
    const char *error = image_write(base, files, n, (const uint8_t *[]){record[0], record[1]});
    if (error) {
        fprintf(stderr, "%s\n", error);
        exit(1);
    }
    memcpy(partition, base + 2 * BS + 16, 16);

    static struct overlay none;
    static uint8_t buffer[ESP_PROBE_BYTES];
    struct esp_disk d = {base_read, nullptr, nullptr, &none, BS, DISK_BLOCKS};
    CHECK(esp_probe(&d, partition, buffer, &place) && place.record && place.first == 2048);
    struct esp_place other;
    uint8_t wrong[16];
    memcpy(wrong, partition, 16);
    wrong[3] ^= 1;
    CHECK(!esp_probe(&d, wrong, buffer, &other));
    CHECK(!esp_probe(&d, partition_zero, buffer, &other));
}

// ---- running the service ----

static struct esp esp;
static struct disk disk;
static struct trace trace;

static void start(enum slot_id slot, bool trial, uint32_t warm)
{
    struct esp_boot boot = {.slot = slot, .trial = trial, .warm_boots = warm, .arm64 = true};
    memcpy(boot.partition, partition, 16);
    struct esp_disk d = disk_of(&disk);
    esp_open(&esp, &d, &boot, &place);
}

static void fresh(enum slot_id slot, bool trial, uint32_t warm)
{
    trace_clear(&trace);
    disk_start(&disk, &trace);
    platter.count = 0;
    start(slot, trial, warm);
}

static void begin_text(char *out, size_t cap, const char *mode, unsigned tries)
{
    size_t at = (size_t)snprintf(out, cap, "tries=%u mode=%s build=20 commit=ab12", tries, mode);
    for (unsigned i = 0; i < 4; i++) {
        uint8_t hash[32];
        sha(new_data[i], new_size[i], hash);
        at += (size_t)snprintf(out + at, cap - at, " %s=%zu:", names[i], new_size[i]);
        for (unsigned k = 0; k < 32; k++)
            at += (size_t)snprintf(out + at, cap - at, "%02x", hash[k]);
    }
}

static enum esp_error begin(const char *mode, unsigned tries)
{
    static char text[512];
    begin_text(text, sizeof text, mode, tries);
    return esp_begin(&esp, text, strlen(text));
}

// Each file in pieces that do not fit the blocks.
static enum esp_error send(size_t piece)
{
    for (unsigned i = 0; i < 4; i++) {
        for (size_t at = 0; at < new_size[i];) {
            size_t n = new_size[i] - at < piece ? new_size[i] - at : piece;
            enum esp_error e = esp_write(&esp, names[i], at, new_data[i] + at, n);
            if (e != ESP_OK)
                return e;
            at += n;
        }
    }
    return ESP_OK;
}

// ---- reading a state as the loader would ----

static bool file_read(const struct overlay *o, unsigned file, uint8_t *out, size_t n)
{
    for (size_t at = 0, i = 0; at < n; at += BS, i++) {
        uint64_t block;
        uint32_t run;
        if (!fat32_locate(&map.file[file], BS, (uint32_t)i, &block, &run))
            return false;
        memcpy(out + at, overlay_at(o, block), n - at < BS ? n - at : BS);
    }
    return true;
}

// The build of the slot if it verifies, else 0.
static uint64_t verify(const struct overlay *o, unsigned slot)
{
    static uint8_t bytes[5120];
    static struct manifest m;
    unsigned first = slot * ESP_SLOT_FILES;
    if (!file_read(o, first + ESP_MANIFEST, bytes, MANIFEST_SIZE_MAX) ||
        !manifest_decode(bytes, MANIFEST_SIZE_MAX, &m) || m.count != 4)
        return 0;
    for (unsigned i = 0; i < 4; i++) {
        uint8_t hash[32];
        if (m.file[i].size > capacity[i] || !file_read(o, first + i, bytes, m.file[i].size))
            return 0;
        sha(bytes, m.file[i].size, hash);
        if (strcmp(m.file[i].name, names[i]) != 0 || memcmp(hash, m.file[i].sha256, 32) != 0)
            return 0;
    }
    return m.build;
}

static bool record_of(const struct overlay *o, struct slot_record *r)
{
    unsigned older;
    return slot_record_read(overlay_at(o, place.copy[0]), BS, overlay_at(o, place.copy[1]), BS, r,
                            &older);
}

static bool in_file(unsigned file, uint64_t block)
{
    for (uint32_t i = 0; i < map.file[file].extents; i++) {
        const struct fat32_extent *x = &map.file[file].extent[i];
        if (block >= x->block && block - x->block < x->count)
            return true;
    }
    return false;
}

static bool in_slot(unsigned slot, uint64_t block)
{
    for (unsigned i = 0; i < ESP_SLOT_FILES; i++) {
        if (in_file(slot * ESP_SLOT_FILES + i, block))
            return true;
    }
    return false;
}

static bool changed(const struct overlay *o, unsigned slot)
{
    for (unsigned i = 0; i < o->count; i++) {
        if (in_slot(slot, o->e[i].block) &&
            memcmp(o->e[i].data, base + (size_t)o->e[i].block * BS, BS) != 0)
            return true;
    }
    return false;
}

// ---- the table of §4.1 ----

struct update_cuts {
    unsigned begun, manifest, staged; // op numbers: a cut at or after
};

// The statements of §7's first row.
static bool update_holds(void *ctx, const struct overlay *o, unsigned cut)
{
    const struct update_cuts *c = ctx;
    struct slot_record r;
    if (!record_of(o, &r) || verify(o, SLOT_A) != 10)
        return false;
    uint64_t b = verify(o, SLOT_B);
    bool trial_b = r.state == SLOT_TRIAL && r.active == SLOT_B;
    if (trial_b && b != 20)
        return false;
    if (!trial_b && changed(o, SLOT_B) && (r.spare || r.active != SLOT_A))
        return false;
    if (cut >= c->staged && !trial_b)
        return false;
    if (cut >= c->begun && cut < c->manifest && b)
        return false;
    // The loader's choice: a slot that verifies, the running one unless on
    // trial.
    struct slot_world w = {.have_record = true, .record = r, .build = {10, b}};
    w.broken = b ? 0 : 1u << SLOT_B;
    struct slot_plan p = slot_choose(&w);
    return p.slot == (p.trial ? SLOT_B : SLOT_A);
}

// Which ops write the manifest of b after `from`.
static unsigned manifest_write(const struct trace *t, unsigned from)
{
    for (unsigned i = from; i < t->count; i++) {
        if (!t->op[i].flush && in_file(ESP_SLOT_FILES + ESP_MANIFEST, t->op[i].block))
            return i;
    }
    return t->count;
}

static void only_writes(const struct trace *t, unsigned slot)
{
    for (unsigned i = 0; i < t->count; i++) {
        for (uint32_t k = 0; !t->op[i].flush && k < t->op[i].count; k++) {
            uint64_t block = t->op[i].block + k;
            CHECK(in_slot(slot, block) || block == place.copy[0] || block == place.copy[1]);
        }
    }
}

// A copy of a trace with one thing done wrong.
static struct trace mutant;

static void copy_op(struct op op)
{
    if (!op.flush) {
        uint8_t *data = malloc((size_t)op.count * BS);
        memcpy(data, op.data, (size_t)op.count * BS);
        op.data = data;
    }
    mutant.op[mutant.count++] = op;
}

static unsigned flush_op(const struct trace *t, unsigned number)
{
    for (unsigned i = 0, n = 0; i < t->count; i++) {
        if (t->op[i].flush && n++ == number)
            return i;
    }
    return t->count;
}

static void without(const struct trace *t, unsigned drop)
{
    trace_clear(&mutant);
    for (unsigned i = 0; i < t->count; i++) {
        if (i != drop)
            copy_op(t->op[i]);
    }
}

// The cut numbers of a mutant: those of the run, less what was taken out before.
static struct update_cuts shifted(struct update_cuts c, unsigned drop)
{
    c.begun -= drop < c.begun;
    c.manifest -= drop < c.manifest;
    c.staged -= drop < c.staged;
    return c;
}

static void test_update_cuts(void)
{
    fresh(SLOT_A, false, 0);
    CHECK(!esp.read_only);
    struct update_cuts c = {};
    CHECK(begin("confirmed", 3) == ESP_OK);
    c.begun = trace.count;
    CHECK(send(700) == ESP_OK);
    CHECK(esp_stage(&esp) == ESP_OK);
    c.staged = trace.count;
    c.manifest = manifest_write(&trace, c.begun);
    only_writes(&trace, SLOT_B);
    CHECK(cut_everywhere(&trace, 200, true, update_holds, &c) == 0);
    struct slot_record r;
    CHECK(record_of(&disk.cache, &r) && r.state == SLOT_TRIAL && r.active == SLOT_B &&
          r.good == SLOT_A && r.tries == 3 && !r.spare);
    CHECK(verify(&disk.cache, SLOT_B) == 20);

    // The mutations of §7: the flushes of steps 1, 2, 5 and 6 dropped, the
    // manifest before the data, step 2 left out. Each must be seen.
    static const unsigned flushes[] = {1, 2, 4, 5};
    for (unsigned i = 0; i < 4; i++) {
        unsigned drop = flush_op(&trace, flushes[i]);
        CHECK(drop < trace.count);
        without(&trace, drop);
        struct update_cuts m = shifted(c, drop);
        bool seen = cut_everywhere(&mutant, 400, true, update_holds, &m) != 0;
        CHECK(seen);
        if (!seen)
            fprintf(stderr, "dropping flush %u was not seen\n", flushes[i]);
    }
    // Step 2: the write after the flush of step 1.
    unsigned zero = flush_op(&trace, 1) + 1;
    without(&trace, zero);
    struct update_cuts m = shifted(c, zero);
    CHECK(cut_everywhere(&mutant, 400, true, update_holds, &m) != 0);
    // The manifest before the data.
    trace_clear(&mutant);
    for (unsigned i = 0; i < c.begun; i++)
        copy_op(trace.op[i]);
    copy_op(trace.op[c.manifest]);
    copy_op((struct op){.flush = true});
    for (unsigned i = c.begun; i < trace.count; i++) {
        if (i != c.manifest)
            copy_op(trace.op[i]);
    }
    // Step 5's place is still where the data is all in and read back.
    m = (struct update_cuts){c.begun, c.manifest + 2, c.staged + 1};
    CHECK(cut_everywhere(&mutant, 400, true, update_holds, &m) != 0);
    trace_clear(&mutant);
}

// ---- across restarts ----

// After a restart the cuts of the second update cannot say when its begin was
// answered in advance, so only what holds at every cut is asked.
static bool restarted_holds(void *ctx, const struct overlay *o, unsigned cut)
{
    const unsigned *staged = ctx;
    struct update_cuts c = {.begun = OPS_MAX * 2, .manifest = 0, .staged = *staged};
    return update_holds(&c, o, cut);
}

static void test_restarts(void)
{
    // How many ops a whole update takes.
    fresh(SLOT_A, false, 0);
    CHECK(begin("confirmed", 3) == ESP_OK && send(5000) == ESP_OK && esp_stage(&esp) == ESP_OK);
    unsigned ops = trace.count;
    for (unsigned k = 0; k < ops; k++) {
        trace_clear(&trace);
        disk_start(&disk, &trace);
        disk.dies_after = k;
        start(SLOT_A, false, 0);
        if (begin("confirmed", 3) == ESP_OK && send(5000) == ESP_OK)
            CHECK(esp_stage(&esp) == ESP_IO_ERROR);
        // The process ends; the device keeps its cache.
        disk.dies_after = OPS_MAX;
        start(SLOT_A, false, 0);
        CHECK(!esp.read_only);
        // A trial that reached the cache is staged over, or stays.
        CHECK(begin("confirmed", 3) == ESP_OK);
        CHECK(send(5000) == ESP_OK && esp_stage(&esp) == ESP_OK);
        unsigned staged = trace.count;
        unsigned bad = cut_everywhere(&trace, 24, true, restarted_holds, &staged);
        CHECK(bad == 0);
        if (bad) {
            fprintf(stderr, "died after %u ops\n", k);
            return;
        }
    }
}

// ---- node and store files ----

static const char *const bodies[3] = {"the first list", "a second, longer list of keys", "third"};

struct pair_cuts {
    unsigned first_done, second_done;
};

// The pair as the next boot reads it: which body, -1 for empty, -2 for junk.
static int body_of(const struct overlay *o, unsigned pair)
{
    static uint8_t copy[2][2048];
    unsigned file = ESP_PAIR_FILES + 2 * pair;
    file_read(o, file, copy[0], 2048);
    file_read(o, file + 1, copy[1], 2048);
    struct slot_envelope_pair p;
    slot_envelope_pick(copy[0], 2048, copy[1], 2048, &p);
    if (p.empty)
        return -1;
    for (int i = 0; i < 3; i++) {
        if (p.current.length == strlen(bodies[i]) &&
            !memcmp(p.current.body, bodies[i], p.current.length))
            return i;
    }
    return -2;
}

static bool pair_holds(void *ctx, const struct overlay *o, unsigned cut)
{
    const struct pair_cuts *c = ctx;
    int body = body_of(o, 1);
    if (cut >= c->second_done)
        return body == 2;
    // The write that was never answered may be there.
    if (cut >= c->first_done)
        return body >= 0;
    return body == -1 || body == 0;
}

static enum esp_error put_body(unsigned i)
{
    return esp_pair_write(&esp, 1, (const uint8_t *)bodies[i], strlen(bodies[i]));
}

static void test_pairs(void)
{
    // Two writes, one restart between a write and its flush, and one more.
    for (unsigned dies = 2; dies <= 3; dies++) {
        trace_clear(&trace);
        disk_start(&disk, &trace);
        start(SLOT_A, false, 0);
        CHECK(put_body(0) == ESP_OK);
        struct pair_cuts c = {.first_done = trace.count};
        // dies_after counts from the start: the first write took 3 ops, its
        // successor writes and then fails to flush.
        disk.dies_after = trace.count + 1;
        CHECK(put_body(1) == ESP_IO_ERROR);
        disk.dies_after = OPS_MAX;
        start(SLOT_A, false, 0);
        CHECK(put_body(2) == ESP_OK);
        c.second_done = trace.count;
        // The second write was never answered: either body may be there.
        const uint8_t *body;
        size_t n;
        CHECK(esp_pair_read(&esp, 1, &body, &n) == ESP_OK && n == 5);
        static struct pair_cuts loose;
        loose = c;
        if (dies == 2)
            CHECK(cut_everywhere(&trace, 200, true, pair_holds, &loose) == 0);
        // Without the restart's first flush, both copies are at risk.
        else {
            unsigned drop = flush_op(&trace, 2);
            CHECK(drop < trace.count);
            without(&trace, drop);
            loose.second_done--;
            CHECK(cut_everywhere(&mutant, 200, true, pair_holds, &loose) != 0);
            trace_clear(&mutant);
        }
    }

    // Warm boots and unproved trials leave them alone.
    fresh(SLOT_A, false, 1);
    CHECK(put_body(0) == ESP_UNCONFIRMED && trace.count == 0);
    CHECK(esp_pair_write(&esp, 99, nullptr, 0) == ESP_UNKNOWN_NAME);
    static uint8_t big[4096];
    fresh(SLOT_A, false, 0);
    CHECK(esp_pair_write(&esp, 1, big, 2048 - SLOT_ENVELOPE_HEADER + 1) == ESP_NO_ROOM);
    CHECK(trace.count == 0);
    CHECK(esp_pair_write(&esp, 1, big, 2048 - SLOT_ENVELOPE_HEADER) == ESP_OK);

    // A flush that fails does not move on: the next write is to the same copy.
    fresh(SLOT_A, false, 0);
    CHECK(put_body(0) == ESP_OK);
    disk.fail_flush = disk.flushes + 1;
    unsigned before = trace.count;
    CHECK(put_body(1) == ESP_IO_ERROR && put_body(2) == ESP_OK);
    CHECK(trace.op[before].block == trace.op[before + 1].block);
    CHECK(body_of(&disk.cache, 1) == 2);
}

// ---- the record ----

struct record_cuts {
    struct slot_record before, after;
    unsigned done;
};

static bool same(const struct slot_record *a, const struct slot_record *b)
{
    return a->active == b->active && a->good == b->good && a->state == b->state &&
           a->tries == b->tries && a->spare == b->spare && a->other == b->other;
}

static bool record_holds(void *ctx, const struct overlay *o, unsigned cut)
{
    const struct record_cuts *c = ctx;
    struct slot_record r;
    if (!record_of(o, &r))
        return false;
    return same(&r, &c->after) || (cut < c->done && same(&r, &c->before));
}

// The disk as a staged and then booted trial of b left it.
static void staged(const char *mode)
{
    fresh(SLOT_A, false, 0);
    CHECK(begin(mode, 2) == ESP_OK && send(5000) == ESP_OK && esp_stage(&esp) == ESP_OK);
    trace_clear(&trace);
    platter = disk.cache; // all of it flushed
    disk.done = disk.flushes = 0;
}

static void test_record(void)
{
    struct record_cuts c;
    staged("confirmed");
    start(SLOT_B, true, 0);
    CHECK(!esp_confirmed(&esp));
    CHECK(begin("confirmed", 3) == ESP_TRIAL_RUNNING);
    CHECK(put_body(0) == ESP_UNCONFIRMED);
    CHECK(esp_commit(&esp, true) == ESP_WRONG_MODE);
    c.before = esp.record;
    CHECK(esp_commit(&esp, false) == ESP_OK);
    CHECK(esp_confirmed(&esp));
    c.after = esp.record;
    c.done = trace.count;
    CHECK(c.after.good == SLOT_B && c.after.state == SLOT_COMMITTED && c.after.spare);
    CHECK(cut_everywhere(&trace, 100, true, record_holds, &c) == 0);
    CHECK(put_body(0) == ESP_OK);
    CHECK(esp_commit(&esp, false) == ESP_NOT_A_TRIAL);
    // Back to a, which the spare holds whole.
    CHECK(esp_rollback(&esp) == ESP_OK && esp.record.good == SLOT_A);

    // Auto mode commits itself; an uncommitted running trial rolled back
    // stays unproved, and nothing may overwrite what it fell back to.
    staged("auto");
    start(SLOT_B, true, 0);
    CHECK(esp_commit(&esp, true) == ESP_OK);
    staged("confirmed");
    start(SLOT_B, true, 0);
    CHECK(esp_rollback(&esp) == ESP_OK && esp.record.state == SLOT_FAILED &&
          esp.record.active == SLOT_A);
    CHECK(!esp_confirmed(&esp) && begin("confirmed", 3) == ESP_TRIAL_RUNNING);
    CHECK(put_body(0) == ESP_UNCONFIRMED);

    // A staged trial is cancelled by rollback and by the next update.
    staged("confirmed");
    start(SLOT_A, false, 0);
    CHECK(esp_commit(&esp, false) == ESP_NOT_RUNNING);
    c.before = esp.record;
    CHECK(esp_other(&esp, 7) == ESP_OK && esp.record.other == 7);
    c.after = esp.record;
    c.done = trace.count;
    CHECK(cut_everywhere(&trace, 100, true, record_holds, &c) == 0);
    CHECK(esp_rollback(&esp) == ESP_OK && esp.record.state == SLOT_COMMITTED &&
          esp.record.active == SLOT_A);
    CHECK(esp_rollback(&esp) == ESP_NO_SPARE);

    // After a warm boot: no commit, but rollback, other and update.
    staged("confirmed");
    start(SLOT_A, false, 2);
    CHECK(esp_commit(&esp, false) == ESP_NOT_RUNNING);
    CHECK(begin("confirmed", 3) == ESP_OK);
    CHECK(esp_commit(&esp, false) == ESP_BUSY && esp_rollback(&esp) == ESP_BUSY);
}

// ---- refusals ----

static enum esp_error try_begin(const char *text)
{
    return esp_begin(&esp, text, strlen(text));
}

static void test_refusals(void)
{
    static char good[512], text[1024];
    begin_text(good, sizeof good, "confirmed", 3);
    const char *files = strstr(good, " boot.efi=");
    fresh(SLOT_A, false, 0);
    const char *hash = strchr(files, ':') + 1;
    struct {
        const char *before;
        enum esp_error want;
    } cases[] = {
        {"tries=0 mode=confirmed build=1", ESP_INVALID},
        {"tries=10 mode=confirmed build=1", ESP_INVALID},
        {"tries=1 mode=never build=1", ESP_INVALID},
        {"tries=1 mode=auto", ESP_INVALID},
        {"tries=1 mode=auto build=1 loader=1:00", ESP_UNKNOWN_NAME},
        {"tries=1 mode=auto build=1 manifest=1:00", ESP_UNKNOWN_NAME},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        snprintf(text, sizeof text, "%s%s", cases[i].before, files);
        CHECK(try_begin(text) == cases[i].want);
    }
    // A name twice, one missing, too large and empty.
    snprintf(text, sizeof text, "%s cmdline=1:%.64s", good, hash);
    CHECK(try_begin(text) == ESP_INVALID);
    snprintf(text, sizeof text, "tries=1 mode=auto build=1 boot.efi=1:%.64s", hash);
    CHECK(try_begin(text) == ESP_INVALID);
    snprintf(text, sizeof text, "tries=1 mode=auto build=1 boot.efi=2049:%.64s", hash);
    CHECK(try_begin(text) == ESP_NO_ROOM);
    snprintf(text, sizeof text, "tries=1 mode=auto build=1 kernel.elf=0:%.64s", hash);
    CHECK(try_begin(text) == ESP_NO_ROOM);
    CHECK(trace.count == 0); // nothing was written by any of them

    CHECK(begin("confirmed", 3) == ESP_OK);
    CHECK(begin("confirmed", 3) == ESP_BUSY);
    CHECK(esp_write(&esp, "manifest", 0, new_data[0], 1) == ESP_UNKNOWN_NAME);
    CHECK(esp_write(&esp, "boot.efi", 1, new_data[0], 1) == ESP_INVALID);
    CHECK(esp_write(&esp, "boot.efi", 0, new_data[0], new_size[0] + 1) == ESP_INVALID);
    CHECK(esp_write(&esp, "boot.efi", 0, new_data[0], 100) == ESP_OK);
    CHECK(esp_stage(&esp) == ESP_INCOMPLETE);
    // Abandoned: nothing further is written, and the slot stays invalid.
    unsigned written = trace.count;
    esp_abort(&esp);
    CHECK(trace.count == written && verify(&disk.cache, SLOT_B) == 0);
    CHECK(esp_write(&esp, "boot.efi", 100, new_data[0], 1) == ESP_INVALID);

    // A read-back that is not what was declared.
    fresh(SLOT_A, false, 0);
    CHECK(begin("confirmed", 3) == ESP_OK);
    new_data[2][77] ^= 1;
    CHECK(send(5000) == ESP_OK);
    new_data[2][77] ^= 1;
    CHECK(esp_stage(&esp) == ESP_MISMATCH);
    struct slot_record r;
    CHECK(record_of(&disk.cache, &r) && r.active == SLOT_A && !r.spare);

    // The first flush fails: read-only from then on.
    fresh(SLOT_A, false, 0);
    disk.fail_flush = 1;
    CHECK(begin("confirmed", 3) == ESP_IO_ERROR);
    CHECK(esp.read_only && begin("confirmed", 3) == ESP_READ_ONLY && trace.count == 0);

    // No record partition, and a record that does not decode.
    struct esp_place without_record = place;
    without_record.record = false;
    struct esp_boot boot = {.slot = SLOT_A, .arm64 = true};
    struct esp_disk d = disk_of(&disk);
    disk_start(&disk, &trace);
    esp_open(&esp, &d, &boot, &without_record);
    CHECK(esp.read_only && begin("confirmed", 3) == ESP_READ_ONLY);
    static const uint8_t junk[BS] = {1};
    overlay_put(&disk.cache, place.copy[0], junk);
    overlay_put(&disk.cache, place.copy[1], junk);
    start(SLOT_A, false, 0);
    CHECK(esp.read_only && esp_commit(&esp, false) == ESP_READ_ONLY);
    CHECK(put_body(0) == ESP_READ_ONLY);

    // A map that is refused: a directory entry that gives a file another's chain.
    disk_start(&disk, &trace);
    uint8_t block[BS];
    uint64_t dir = map.file[ESP_KERNEL].dir_block;
    memcpy(block, base + dir * BS, BS);
    uint32_t a = map.file[ESP_KERNEL].dir_offset, b = map.file[ESP_BOOTFS].dir_offset;
    CHECK(dir == map.file[ESP_BOOTFS].dir_block);
    memcpy(block + a + 26, block + b + 26, 2);
    memcpy(block + a + 20, block + b + 20, 2);
    overlay_put(&disk.cache, dir, block);
    trace_clear(&trace);
    start(SLOT_A, false, 0);
    CHECK(esp.read_only && begin("confirmed", 3) == ESP_READ_ONLY && trace.count == 0);
}

// ---- update-loader (§3.5) ----

struct swap_cuts {
    uint64_t dir;
    const uint8_t *after; // the directory block rotated
    unsigned done;
};

// BOOT's chain holds one of the two loaders wherever the block is whole.
static bool swap_holds(void *ctx, const struct overlay *o, unsigned cut)
{
    const struct swap_cuts *c = ctx;
    const uint8_t *block = overlay_at(o, c->dir);
    bool before = !memcmp(block, base + c->dir * BS, BS);
    bool after = !memcmp(block, c->after, BS);
    if (!before && !after)
        return cut < c->done; // torn: the one unprotected window
    if (cut >= c->done && !after)
        return false;
    static struct fat32_map now;
    static struct fat32_scratch scratch;
    static const struct fat32_want want[1] = {{"EFI/vectra/BOOTAA64.EFI"}};
    const struct fat32_disk d = {base_read, (void *)o, BS, place.first, place.blocks};
    if (fat32_map_build(&d, want, 1, &scratch, &now) != FAT32_OK)
        return false;
    static uint8_t bytes[4096];
    for (size_t at = 0, i = 0; at < sizeof bytes; at += BS, i++) {
        uint64_t lba;
        uint32_t run;
        if (!fat32_locate(&now.file[0], BS, (uint32_t)i, &lba, &run))
            return false;
        memcpy(bytes + at, overlay_at(o, lba), BS);
    }
    return before ? !memcmp(bytes, old_loader, sizeof old_loader)
                  : !memcmp(bytes, new_loader, sizeof new_loader);
}

static enum esp_error loader_begin(void)
{
    static char text[128];
    uint8_t hash[32];
    sha(new_loader, sizeof new_loader, hash);
    int at = snprintf(text, sizeof text, "%zu:", sizeof new_loader);
    for (unsigned k = 0; k < 32; k++)
        at += snprintf(text + at, sizeof text - (size_t)at, "%02x", hash[k]);
    return esp_loader_begin(&esp, text, strlen(text));
}

static void test_loader(void)
{
    fresh(SLOT_A, false, 0);
    CHECK(loader_begin() == ESP_OK);
    CHECK(loader_begin() == ESP_BUSY);
    CHECK(esp_loader_write(&esp, 0, new_loader, 1000) == ESP_OK);
    CHECK(esp_loader_swap(&esp) == ESP_INCOMPLETE);
    CHECK(esp_loader_write(&esp, 1000, new_loader + 1000, sizeof new_loader - 1000) == ESP_OK);
    uint64_t dir = map.file[ESP_LOADER].dir_block;
    CHECK(esp_loader_swap(&esp) == ESP_OK);
    static uint8_t after[BS];
    memcpy(after, overlay_at(&disk.cache, dir), BS);
    struct swap_cuts c = {dir, after, trace.count};
    CHECK(cut_everywhere(&trace, 100, true, swap_holds, &c) == 0);
    for (unsigned i = 0; i < trace.count; i++) {
        for (uint32_t k = 0; !trace.op[i].flush && k < trace.op[i].count; k++) {
            uint64_t block = trace.op[i].block + k;
            CHECK(in_file(ESP_LOADER_NEW, block) || block == dir);
        }
    }
    // The map is the new one: a second loader goes where the oldest was.
    CHECK(esp.map.file[ESP_LOADER_NEW].extent[0].block == map.file[ESP_LOADER_OLD].extent[0].block);
    CHECK(loader_begin() == ESP_OK);
    esp_abort(&esp);

    // The flush before the block, dropped: BOOT may name junk.
    unsigned write_of_dir = 0;
    for (unsigned i = 0; i < trace.count; i++) {
        if (!trace.op[i].flush && trace.op[i].block == dir)
            write_of_dir = i;
    }
    without(&trace, write_of_dir - 1);
    c.done--;
    CHECK(cut_everywhere(&mutant, 200, true, swap_holds, &c) != 0);
    trace_clear(&mutant);

    // Refused on an unproved boot.
    fresh(SLOT_A, false, 1);
    CHECK(loader_begin() == ESP_OK);
    CHECK(esp_loader_write(&esp, 0, new_loader, sizeof new_loader) == ESP_OK);
    CHECK(esp_loader_swap(&esp) == ESP_UNCONFIRMED);
}

int main(void)
{
    make_disk();
    static struct fat32_scratch scratch;
    static struct overlay none;
    static struct fat32_want want[ESP_FILES];
    static char paths[ESP_FILES][32];
    for (unsigned s = 0; s < 2; s++) {
        for (unsigned i = 0; i < ESP_SLOT_FILES; i++)
            snprintf(paths[s * ESP_SLOT_FILES + i], 32, "vectra/%c/%s", 'a' + (int)s,
                     i < 4 ? names[i] : "manifest");
    }
    strcpy(paths[ESP_LOADER], "EFI/vectra/BOOTAA64.EFI");
    strcpy(paths[ESP_LOADER_OLD], "EFI/vectra/LOADER.OLD");
    strcpy(paths[ESP_LOADER_NEW], "EFI/vectra/LOADER.NEW");
    for (unsigned p = 0; p < ESP_PAIRS; p++) {
        for (unsigned i = 0; i < 2; i++)
            snprintf(paths[ESP_PAIR_FILES + 2 * p + i], 32, "vectra/%s.%u", esp_pair_name(p), i);
    }
    for (unsigned i = 0; i < ESP_FILES; i++)
        want[i].path = paths[i];
    const struct fat32_disk d = {base_read, &none, BS, place.first, place.blocks};
    CHECK(fat32_map_build(&d, want, ESP_FILES, &scratch, &map) == FAT32_OK);
    if (vx_test_failures)
        return TEST_RESULT();
    test_refusals();
    test_record();
    test_pairs();
    test_update_cuts();
    test_loader();
    test_restarts();
    trace_clear(&trace);
    printf("esp model: %llu states after power cuts\n", cases_tried);
    free(base);
    return TEST_RESULT();
}
