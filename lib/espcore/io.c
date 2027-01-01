// SPDX-License-Identifier: BSD-2-Clause
// Every write of the disk is here (M05-3 §2, §4.1), and the update-loader's one
// directory block in loader.c.
#include <sha256/sha256.h>
#include "internal.h"

static const char *const names[ESP_ERRORS] = {
    [ESP_OK] = "ok",
    [ESP_BUSY] = "busy",
    [ESP_TRIAL_RUNNING] = "trialRunning",
    [ESP_READ_ONLY] = "readOnly",
    [ESP_UNKNOWN_NAME] = "unknownName",
    [ESP_NO_ROOM] = "noRoom",
    [ESP_INVALID] = "invalid",
    [ESP_INCOMPLETE] = "incomplete",
    [ESP_MISMATCH] = "mismatch",
    [ESP_IO_ERROR] = "io",
    [ESP_NOT_RUNNING] = "notRunning",
    [ESP_NOT_A_TRIAL] = "notATrial",
    [ESP_NO_SPARE] = "noSpare",
    [ESP_WRONG_MODE] = "wrongMode",
    [ESP_UNCONFIRMED] = "unconfirmed",
};

const char *esp_error_name(enum esp_error e)
{
    return (unsigned)e < ESP_ERRORS ? names[e] : "unknown";
}

bool esp_flush(struct esp *e)
{
    return e->disk.flush(e->disk.ctx);
}

bool esp_ready(struct esp *e)
{
    if (e->read_only)
        return false;
    if (e->flushed)
        return true;
    // What was read may be a write not yet durable, of an instance before this
    // one: it is made so before anything is written over its other copy.
    if (!esp_flush(e)) {
        e->read_only = "the disk cannot be flushed";
        return false;
    }
    e->flushed = true;
    return true;
}

uint32_t esp_blocks(const struct esp *e, unsigned file)
{
    return fat32_blocks(&e->map.file[file], e->disk.block_size);
}

// The runs of [index, index + count) of a file, each handed to the disk.
static bool transfer(struct esp *e, unsigned file, uint32_t index, uint32_t count, uint8_t *in,
                     const uint8_t *out)
{
    uint32_t bs = e->disk.block_size, total = esp_blocks(e, file);
    if (index > total || count > total - index)
        return false;
    while (count) {
        uint64_t block;
        uint32_t run;
        if (!fat32_locate(&e->map.file[file], bs, index, &block, &run))
            return false;
        run = run < count ? run : count;
        run = run < ESP_IO / bs ? run : ESP_IO / bs;
        bool ok = out ? e->disk.write(e->disk.ctx, block, run, out)
                      : e->disk.read(e->disk.ctx, block, run, in);
        if (!ok)
            return false;
        if (out)
            out += (size_t)run * bs;
        else
            in += (size_t)run * bs;
        index += run;
        count -= run;
    }
    return true;
}

bool esp_put(struct esp *e, unsigned file, uint32_t index, uint32_t count, const void *data)
{
    return !e->read_only && e->flushed && transfer(e, file, index, count, nullptr, data);
}

bool esp_get(struct esp *e, unsigned file, uint32_t index, uint32_t count, void *out)
{
    return transfer(e, file, index, count, out, nullptr);
}

bool esp_hash(struct esp *e, unsigned file, uint64_t size, uint8_t out[32])
{
    uint32_t bs = e->disk.block_size, most = ESP_IO / bs;
    struct sha256 hash;
    sha256_init(&hash);
    for (uint32_t index = 0; size;) {
        uint64_t blocks = (size + bs - 1) / bs;
        uint32_t count = blocks < most ? (uint32_t)blocks : most;
        if (!esp_get(e, file, index, count, e->io))
            return false;
        size_t n = (uint64_t)count * bs < size ? (size_t)count * bs : (size_t)size;
        sha256_update(&hash, e->io, n);
        size -= n;
        index += count;
    }
    sha256_final(&hash, out);
    return true;
}

bool esp_record_write(struct esp *e, struct slot_record next)
{
    if (!esp_ready(e))
        return false;
    next.seq = e->record.seq + 1;
    memset(e->io, 0, e->disk.block_size);
    slot_record_encode(&next, e->io);
    if (!e->disk.write(e->disk.ctx, e->place.copy[e->older], 1, e->io) || !esp_flush(e))
        return false;
    e->record = next;
    e->older ^= 1;
    return true;
}

enum esp_error esp_stream(struct esp *e, struct esp_upload_file *f, uint64_t offset,
                          const uint8_t *data, size_t n)
{
    uint32_t bs = e->disk.block_size;
    if (offset != f->written || n > f->size - f->written)
        return ESP_INVALID;
    while (n) {
        uint32_t fill = (uint32_t)(f->written % bs);
        uint32_t index = (uint32_t)(f->written / bs);
        if (!fill && n >= bs) {
            size_t whole = n / bs < ESP_IO / bs ? n / bs : ESP_IO / bs;
            if (!esp_put(e, f->file, index, (uint32_t)whole, data))
                return ESP_IO_ERROR;
            f->written += whole * bs;
            data += whole * bs;
            n -= whole * bs;
            continue;
        }
        size_t take = n < bs - fill ? n : bs - fill;
        memcpy(f->tail + fill, data, take);
        f->written += take;
        data += take;
        n -= take;
        if (fill + take == bs || f->written == f->size) {
            memset(f->tail + fill + take, 0, bs - fill - take);
            if (!esp_put(e, f->file, index, 1, f->tail))
                return ESP_IO_ERROR;
        }
    }
    return ESP_OK;
}

// ---- words ----

bool esp_next_word(const char **text, size_t *n, struct esp_word *out)
{
    while (*n && (**text == ' ' || **text == '\n'))
        (*text)++, (*n)--;
    out->at = *text;
    out->n = 0;
    while (*n && **text != ' ' && **text != '\n')
        (*text)++, (*n)--, out->n++;
    return out->n != 0;
}

bool esp_word_is(struct esp_word w, const char *s)
{
    return strlen(s) == w.n && !memcmp(w.at, s, w.n);
}

bool esp_number(struct esp_word w, uint64_t *out)
{
    uint64_t v = 0;
    if (!w.n || w.n > 19)
        return false;
    for (size_t i = 0; i < w.n; i++) {
        if (w.at[i] < '0' || w.at[i] > '9')
            return false;
        v = v * 10 + (uint64_t)(w.at[i] - '0');
    }
    *out = v;
    return true;
}

static int digit(char c)
{
    return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
}

bool esp_size_hash(struct esp_word w, uint64_t *size, uint8_t sha256[32])
{
    size_t colon = 0;
    while (colon < w.n && w.at[colon] != ':')
        colon++;
    if (colon == w.n || w.n - colon - 1 != 64 ||
        !esp_number((struct esp_word){w.at, colon}, size))
        return false;
    const char *hex = w.at + colon + 1;
    for (int i = 0; i < 32; i++) {
        int high = digit(hex[2 * i]), low = digit(hex[2 * i + 1]);
        if (high < 0 || low < 0)
            return false;
        sha256[i] = (uint8_t)(high << 4 | low);
    }
    return true;
}
