// SPDX-License-Identifier: BSD-2-Clause
#include <rt/format.h>
#include "internal.h"

struct text {
    char *at;
    size_t n, cap;
};

[[gnu::format(printf, 2, 3)]] static void line(struct text *t, const char *fmt, ...)
{
    if (t->n >= t->cap)
        return;
    va_list ap;
    va_start(ap, fmt);
    size_t n = vx_vsnprintf(t->at + t->n, t->cap - t->n, fmt, ap);
    va_end(ap);
    t->n = n < t->cap - t->n ? t->n + n : t->cap;
}

static const char *mode_name(enum slot_mode m)
{
    return m == SLOT_AUTO ? "auto" : m == SLOT_MANUAL ? "manual" : "confirmed";
}

size_t esp_status(struct esp *e, char *out, size_t cap)
{
    struct text t = {out, 0, cap};
    line(&t, "running=%c trial=%u warm=%u confirmed=%u\n",
         e->boot.slot == SLOT_A   ? 'a'
         : e->boot.slot == SLOT_B ? 'b'
                                  : '?',
         e->boot.trial ? 1u : 0u, e->boot.warm_boots, esp_confirmed(e) ? 1u : 0u);
    if (e->have_record) {
        const struct slot_record *r = &e->record;
        line(&t, "record seq=%llu active=%c good=%c state=%s tries=%u spare=%u mode=%s\n",
             (unsigned long long)r->seq, 'a' + (int)r->active, 'a' + (int)r->good,
             r->state == SLOT_TRIAL    ? "trial"
             : r->state == SLOT_FAILED ? "failed"
                                       : "committed",
             r->tries, r->spare ? 1u : 0u, mode_name(r->mode));
    }
    // A manifest that decodes; the loader also checks the files.
    for (unsigned s = 0; s < 2; s++) {
        unsigned file = s * ESP_SLOT_FILES + ESP_MANIFEST;
        uint32_t bs = e->disk.block_size;
        uint32_t most = (MANIFEST_SIZE_MAX + bs - 1) / bs;
        if (!e->map.file[file].present)
            continue;
        uint32_t blocks = esp_blocks(e, file) < most ? esp_blocks(e, file) : most;
        size_t n = (size_t)blocks * bs < e->map.file[file].capacity ? (size_t)blocks * bs
                                                                    : e->map.file[file].capacity;
        static struct manifest m;
        static uint8_t bytes[2 * FAT32_BLOCK_MAX];
        static_assert(MANIFEST_SIZE_MAX + FAT32_BLOCK_MAX <= sizeof bytes);
        if (esp_get(e, file, 0, blocks, bytes) && manifest_decode(bytes, n, &m))
            line(&t, "slot-%c manifest=ok build=%llu commit=%s\n", 'a' + (int)s,
                 (unsigned long long)m.build, m.commit[0] ? m.commit : "-");
        else
            line(&t, "slot-%c manifest=bad\n", 'a' + (int)s);
    }
    if (e->upload != ESP_IDLE)
        line(&t, "%s\n", e->upload == ESP_UPDATE ? "updating" : "updating the loader");
    if (e->read_only)
        line(&t, "read-only: %s\n", e->read_only);
    return t.n;
}
