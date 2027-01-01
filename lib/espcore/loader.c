// SPDX-License-Identifier: BSD-2-Clause
// update-loader (M05-3 §3.5): the new loader into LOADER.NEW, then the three
// directory entries' chains rotated by one write of one block.
#include "internal.h"

static enum esp_error failed(struct esp *e, enum esp_error why)
{
    esp_abort(e);
    return why;
}

static bool rotatable(const struct esp *e)
{
    const struct fat32_file *f = e->map.file;
    return fat32_rotatable(&f[ESP_LOADER], &f[ESP_LOADER_OLD], &f[ESP_LOADER_NEW]);
}

enum esp_error esp_loader_begin(struct esp *e, const char *text, size_t n)
{
    if (e->upload != ESP_IDLE)
        return ESP_BUSY;
    if (e->read_only)
        return ESP_READ_ONLY;
    if (!rotatable(e))
        return ESP_UNKNOWN_NAME;
    struct esp_word w, rest;
    struct esp_upload_file *f = &e->file[0];
    *f = (struct esp_upload_file){.file = ESP_LOADER_NEW};
    if (!esp_next_word(&text, &n, &w) || !esp_size_hash(w, &f->size, f->sha256) ||
        esp_next_word(&text, &n, &rest))
        return ESP_INVALID;
    if (!f->size || f->size > e->map.file[ESP_LOADER_NEW].capacity)
        return ESP_NO_ROOM;
    if (!esp_ready(e))
        return ESP_READ_ONLY;
    e->files = 1;
    e->upload = ESP_LOADING;
    return ESP_OK;
}

enum esp_error esp_loader_write(struct esp *e, uint64_t offset, const uint8_t *data, size_t n)
{
    if (e->upload != ESP_LOADING)
        return ESP_INVALID;
    enum esp_error err = esp_stream(e, &e->file[0], offset, data, n);
    return err == ESP_IO_ERROR ? failed(e, err) : err;
}

enum esp_error esp_loader_swap(struct esp *e)
{
    if (e->upload != ESP_LOADING)
        return ESP_INVALID;
    const struct esp_upload_file *f = &e->file[0];
    if (f->written != f->size)
        return ESP_INCOMPLETE;
    if (!esp_confirmed(e))
        return failed(e, ESP_UNCONFIRMED);
    uint32_t bs = e->disk.block_size, total = esp_blocks(e, ESP_LOADER_NEW);
    memset(e->io, 0, ESP_IO);
    for (uint32_t at = (uint32_t)((f->size + bs - 1) / bs); at < total;) {
        uint32_t count = total - at < ESP_IO / bs ? total - at : ESP_IO / bs;
        if (!esp_put(e, ESP_LOADER_NEW, at, count, e->io))
            return failed(e, ESP_IO_ERROR);
        at += count;
    }
    // Step 1: durable. Step 2: read back and hashed.
    if (!esp_flush(e))
        return failed(e, ESP_IO_ERROR);
    uint8_t hash[32];
    if (!esp_hash(e, ESP_LOADER_NEW, f->size, hash))
        return failed(e, ESP_IO_ERROR);
    if (memcmp(hash, f->sha256, 32) != 0)
        return failed(e, ESP_MISMATCH);
    // Step 3: the one write of metadata.
    const struct fat32_file *boot = &e->map.file[ESP_LOADER], *old = &e->map.file[ESP_LOADER_OLD],
                            *new_ = &e->map.file[ESP_LOADER_NEW];
    uint64_t block = boot->dir_block;
    // The block lies in the ESP: the map was read from it.
    if (block < e->place.first || block - e->place.first >= e->place.blocks ||
        !e->disk.read(e->disk.ctx, block, 1, e->io) ||
        !fat32_rotate(e->io, bs, boot, old, new_))
        return failed(e, ESP_IO_ERROR);
    // Step 4. From the write on, the map no longer says which chain is the
    // loader's until it is read again: a failure leaves nothing to be written.
    bool ok = e->disk.write(e->disk.ctx, block, 1, e->io) && esp_flush(e);
    esp_abort(e);
    if (!ok) {
        e->read_only = "a write of the loader's directory block failed";
        return ESP_IO_ERROR;
    }
    if (!esp_build_map(e))
        return ESP_IO_ERROR;
    return ESP_OK;
}
