// SPDX-License-Identifier: BSD-2-Clause
// The node files and the store (M05-3 §3.4): two copies, the older written.
#include "internal.h"

enum esp_error esp_pair_read(struct esp *e, unsigned p, const uint8_t **body, size_t *n)
{
    *body = e->copy[0];
    *n = 0;
    if (p >= ESP_PAIRS || !e->pair[p].usable)
        return ESP_UNKNOWN_NAME;
    const struct esp_pair *pair = &e->pair[p];
    if (pair->empty)
        return ESP_OK;
    unsigned file = ESP_PAIR_FILES + 2 * p + (pair->target ^ 1);
    if (!esp_get(e, file, 0, esp_blocks(e, file), e->copy[0]))
        return ESP_IO_ERROR;
    struct slot_envelope envelope;
    if (!slot_envelope_decode(e->copy[0], e->map.file[file].capacity, &envelope))
        return ESP_IO_ERROR;
    *body = envelope.body;
    *n = envelope.length;
    return ESP_OK;
}

enum esp_error esp_pair_write(struct esp *e, unsigned p, const uint8_t *body, size_t n)
{
    if (p >= ESP_PAIRS || !e->pair[p].usable)
        return e->read_only ? ESP_READ_ONLY : ESP_UNKNOWN_NAME;
    if (e->read_only)
        return ESP_READ_ONLY;
    // Both slots share these files: a system not yet proved leaves them.
    if (!esp_confirmed(e))
        return ESP_UNCONFIRMED;
    struct esp_pair *pair = &e->pair[p];
    unsigned file = ESP_PAIR_FILES + 2 * p + pair->target;
    size_t used = slot_envelope_encode(pair->next_seq, body, n, e->copy[1],
                                       e->map.file[file].capacity);
    if (!used)
        return ESP_NO_ROOM;
    uint32_t bs = e->disk.block_size, blocks = (uint32_t)((used + bs - 1) / bs);
    // A capacity that is not whole blocks: the rest of the last is zeros too.
    size_t cap = e->map.file[file].capacity;
    if ((size_t)blocks * bs > cap)
        memset(e->copy[1] + cap, 0, (size_t)blocks * bs - cap);
    if (!esp_ready(e) || !esp_put(e, file, 0, blocks, e->copy[1]) || !esp_flush(e))
        return ESP_IO_ERROR;
    pair->empty = false;
    pair->target ^= 1;
    pair->next_seq++;
    return ESP_OK;
}
