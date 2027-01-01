// SPDX-License-Identifier: BSD-2-Clause
#include <acpidev/acpidev.h>
#include <rt/string.h>

static bool terminated(const char *s, size_t size)
{
    return strnlen(s, size) < size;
}

bool acpidev_check(const void *answer, size_t size)
{
    const struct acpidev_header *h = answer;
    if (size < sizeof *h || h->magic != ACPIDEV_MAGIC || h->bytes < sizeof *h || h->bytes > size ||
        h->count > ACPIDEV_RECORDS)
        return false;
    size_t at = sizeof *h;
    for (uint32_t i = 0; i < h->count; i++) {
        const struct acpidev_record *r = (const void *)((const uint8_t *)answer + at);
        if (h->bytes - at < sizeof *r || r->length % 8 || r->length < sizeof *r ||
            r->length > h->bytes - at || r->resources > ACPIDEV_RESOURCES ||
            r->property_bytes > ACPIDEV_PROPERTY_BYTES ||
            sizeof *r + r->resources * sizeof(struct acpidev_resource) + r->property_bytes >
                r->length)
            return false;
        if (!terminated(r->path, sizeof r->path) || !terminated(r->hid, sizeof r->hid) ||
            !terminated(r->uid, sizeof r->uid))
            return false;
        for (unsigned k = 0; k < ACPIDEV_CIDS; k++)
            if (!terminated(r->cid[k], sizeof r->cid[k]))
                return false;
        for (unsigned k = 0; k < r->resources; k++)
            if (acpidev_resources(r)[k].kind > ACPIDEV_IRQ)
                return false;
        at += r->length;
    }
    return at == h->bytes;
}

const struct acpidev_record *acpidev_next(const void *answer, const struct acpidev_record *after)
{
    const struct acpidev_header *h = answer;
    const uint8_t *first = (const uint8_t *)answer + sizeof *h;
    const uint8_t *next = after ? (const uint8_t *)after + after->length : first;
    return next < (const uint8_t *)answer + h->bytes ? (const void *)next : nullptr;
}
