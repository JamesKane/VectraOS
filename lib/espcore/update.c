// SPDX-License-Identifier: BSD-2-Clause
// A slot update and the operations on the record (M05-3 §3.2, §3.3, §4.1). The
// order of the writes is the design: a cut at any of them leaves the running
// slot and a record that boots it.
#include "internal.h"

static const char *const slot_names[ESP_SLOT_FILES] = {"boot.efi", "kernel.elf", "bootfs.img",
                                                       "cmdline", "manifest"};

void esp_abort(struct esp *e)
{
    e->upload = ESP_IDLE;
    e->files = 0;
}

static enum esp_error failed(struct esp *e, enum esp_error why)
{
    esp_abort(e);
    return why;
}

static void done(struct esp *e, unsigned step)
{
    if (e->step)
        e->step(e, step);
}

// The running slot is a trial that is not committed, or one rolled back and
// still running: the other slot is what it would fall back to.
static bool trial_running(const struct esp *e)
{
    enum slot_id target;
    return slot_inactive(&e->record, e->boot.slot, &target) != SLOT_OK || !esp_proved(e);
}

// The words of begin, into e. Nothing is written.
static enum esp_error parse_begin(struct esp *e, const char *text, size_t n)
{
    unsigned base = e->target == SLOT_A ? 0 : ESP_SLOT_FILES, seen = 0, given = 0;
    struct esp_word w;
    while (esp_next_word(&text, &n, &w)) {
        size_t eq = 0;
        while (eq < w.n && w.at[eq] != '=')
            eq++;
        if (eq == w.n)
            return ESP_INVALID;
        struct esp_word key = {w.at, eq}, value = {w.at + eq + 1, w.n - eq - 1};
        uint64_t number = 0;
        if (esp_word_is(key, "tries")) {
            if (given & 1 || !esp_number(value, &number) || number < 1 || number > 9)
                return ESP_INVALID;
            given |= 1;
            e->tries = (unsigned)number;
        } else if (esp_word_is(key, "mode")) {
            if (given & 2)
                return ESP_INVALID;
            given |= 2;
            if (esp_word_is(value, "confirmed"))
                e->mode = SLOT_CONFIRMED;
            else if (esp_word_is(value, "auto"))
                e->mode = SLOT_AUTO;
            else if (esp_word_is(value, "manual"))
                e->mode = SLOT_MANUAL;
            else
                return ESP_INVALID;
        } else if (esp_word_is(key, "build")) {
            if (given & 4 || !esp_number(value, &e->build))
                return ESP_INVALID;
            given |= 4;
        } else if (esp_word_is(key, "commit")) {
            if (given & 8 || value.n >= sizeof e->commit)
                return ESP_INVALID;
            for (size_t i = 0; i < value.n; i++) {
                if (!((value.at[i] >= '0' && value.at[i] <= '9') ||
                      (value.at[i] >= 'a' && value.at[i] <= 'f')))
                    return ESP_INVALID;
            }
            given |= 8;
            memcpy(e->commit, value.at, value.n);
            e->commit[value.n] = '\0';
        } else {
            // The manifest is this service's to write; a loader name is none of
            // a slot's.
            unsigned i = 0;
            while (i < ESP_MANIFEST && !esp_word_is(key, slot_names[i]))
                i++;
            if (i == ESP_MANIFEST || !e->map.file[base + i].present)
                return ESP_UNKNOWN_NAME;
            if (seen & 1u << i || e->files == ESP_UPLOAD_MAX)
                return ESP_INVALID;
            seen |= 1u << i;
            struct esp_upload_file *f = &e->file[e->files++];
            *f = (struct esp_upload_file){.file = base + i};
            if (!esp_size_hash(value, &f->size, f->sha256))
                return ESP_INVALID;
            if ((!f->size && i != ESP_CMDLINE) || f->size > e->map.file[base + i].capacity)
                return ESP_NO_ROOM;
        }
    }
    return (given & 7) == 7 && seen == (1u << ESP_MANIFEST) - 1 ? ESP_OK : ESP_INVALID;
}

enum esp_error esp_begin(struct esp *e, const char *text, size_t n)
{
    if (e->upload != ESP_IDLE)
        return ESP_BUSY;
    if (e->read_only)
        return ESP_READ_ONLY;
    if (trial_running(e))
        return ESP_TRIAL_RUNNING;
    e->target = e->boot.slot == SLOT_A ? SLOT_B : SLOT_A;
    e->files = 0;
    e->commit[0] = '\0';
    unsigned manifest = (e->target == SLOT_A ? 0 : ESP_SLOT_FILES) + ESP_MANIFEST;
    if (!e->map.file[manifest].present || !esp_blocks(e, manifest))
        return ESP_UNKNOWN_NAME;
    enum esp_error err = parse_begin(e, text, n);
    if (err != ESP_OK)
        return failed(e, err);

    // Step 1: the record no longer counts on the target.
    struct slot_record r = e->record;
    if (slot_writing(&r, e->boot.slot) != SLOT_OK)
        return failed(e, ESP_TRIAL_RUNNING);
    if (!esp_record_write(e, r))
        return failed(e, ESP_IO_ERROR);
    done(e, 1);
    // Step 2: the target no longer verifies.
    memset(e->io, 0, e->disk.block_size);
    if (!esp_put(e, manifest, 0, 1, e->io) || !esp_flush(e))
        return failed(e, ESP_IO_ERROR);
    done(e, 2);
    e->upload = ESP_UPDATE;
    return ESP_OK;
}

enum esp_error esp_write(struct esp *e, const char *name, uint64_t offset, const uint8_t *data,
                         size_t n)
{
    if (e->upload != ESP_UPDATE)
        return ESP_INVALID;
    for (unsigned i = 0; i < e->files; i++) {
        if (strcmp(name, slot_names[e->file[i].file % ESP_SLOT_FILES]) != 0)
            continue;
        enum esp_error err = esp_stream(e, &e->file[i], offset, data, n); // step 3
        if (err == ESP_OK)
            done(e, 3);
        return err == ESP_IO_ERROR ? failed(e, err) : err;
    }
    return ESP_UNKNOWN_NAME;
}

enum esp_error esp_stage(struct esp *e)
{
    if (e->upload != ESP_UPDATE)
        return ESP_INVALID;
    for (unsigned i = 0; i < e->files; i++) {
        if (e->file[i].written != e->file[i].size)
            return ESP_INCOMPLETE;
    }
    // Step 4: durable, then read back and hashed.
    if (!esp_flush(e))
        return failed(e, ESP_IO_ERROR);
    static struct manifest m;
    m = (struct manifest){.arch = e->boot.arm64 ? MANIFEST_ARM64 : MANIFEST_AMD64,
                          .build = e->build,
                          .count = e->files};
    memcpy(m.commit, e->commit, sizeof m.commit);
    for (unsigned i = 0; i < e->files; i++) {
        const struct esp_upload_file *f = &e->file[i];
        uint8_t hash[32];
        if (!esp_hash(e, f->file, f->size, hash))
            return failed(e, ESP_IO_ERROR);
        if (memcmp(hash, f->sha256, 32) != 0)
            return failed(e, ESP_MISMATCH);
        const char *name = slot_names[f->file % ESP_SLOT_FILES];
        memcpy(m.file[i].name, name, strlen(name) + 1);
        m.file[i].size = f->size;
        memcpy(m.file[i].sha256, f->sha256, 32);
    }
    done(e, 4);
    // Step 5: the manifest.
    unsigned manifest = (e->target == SLOT_A ? 0 : ESP_SLOT_FILES) + ESP_MANIFEST;
    uint32_t bs = e->disk.block_size;
    uint8_t bytes[MANIFEST_SIZE_MAX];
    size_t size = manifest_encode(&m, bytes, sizeof bytes);
    uint32_t blocks = (uint32_t)((size + bs - 1) / bs);
    if (!size || size > e->map.file[manifest].capacity)
        return failed(e, ESP_NO_ROOM);
    memset(e->io, 0, (size_t)blocks * bs);
    memcpy(e->io, bytes, size);
    if (!esp_put(e, manifest, 0, blocks, e->io) || !esp_flush(e))
        return failed(e, ESP_IO_ERROR);
    static struct manifest back;
    memset(e->io, 0, (size_t)blocks * bs);
    if (!esp_get(e, manifest, 0, blocks, e->io))
        return failed(e, ESP_IO_ERROR);
    if (memcmp(e->io, bytes, size) != 0 || !manifest_decode(e->io, size, &back))
        return failed(e, ESP_MISMATCH);
    done(e, 5);
    // Step 6: the trial.
    struct slot_record r = e->record;
    if (slot_stage(&r, e->target, e->tries, e->mode) != SLOT_OK)
        return failed(e, ESP_INVALID);
    if (!esp_record_write(e, r))
        return failed(e, ESP_IO_ERROR);
    done(e, 6);
    esp_abort(e);
    return ESP_OK;
}

// ---- commit, rollback, other ----

static enum esp_error of_slot(enum slot_error e)
{
    switch (e) {
    case SLOT_OK:
        return ESP_OK;
    case SLOT_NOT_A_TRIAL:
        return ESP_NOT_A_TRIAL;
    case SLOT_NOT_RUNNING:
        return ESP_NOT_RUNNING;
    case SLOT_NO_SPARE:
        return ESP_NO_SPARE;
    case SLOT_TRIAL_RUNNING:
        return ESP_TRIAL_RUNNING;
    default:
        return ESP_INVALID;
    }
}

static enum esp_error change(struct esp *e, struct slot_record r, enum slot_error err)
{
    if (err != SLOT_OK)
        return of_slot(err);
    return esp_record_write(e, r) ? ESP_OK : ESP_IO_ERROR;
}

static enum esp_error may_change(const struct esp *e)
{
    return e->upload != ESP_IDLE ? ESP_BUSY : e->read_only ? ESP_READ_ONLY : ESP_OK;
}

enum esp_error esp_commit(struct esp *e, bool automatic)
{
    enum esp_error err = may_change(e);
    if (err != ESP_OK)
        return err;
    // What runs is not what the slot holds.
    if (e->boot.warm_boots)
        return ESP_NOT_RUNNING;
    if (automatic && e->record.mode != SLOT_AUTO)
        return ESP_WRONG_MODE;
    struct slot_record r = e->record;
    enum slot_error s = slot_commit(&r, e->boot.slot);
    return change(e, r, s);
}

enum esp_error esp_rollback(struct esp *e)
{
    enum esp_error err = may_change(e);
    if (err != ESP_OK)
        return err;
    struct slot_record r = e->record;
    enum slot_error s = slot_rollback(&r, e->boot.slot);
    return change(e, r, s);
}

enum esp_error esp_other(struct esp *e, uint16_t entry)
{
    enum esp_error err = may_change(e);
    if (err != ESP_OK)
        return err;
    struct slot_record r = e->record;
    r.other = entry;
    return change(e, r, SLOT_OK);
}
