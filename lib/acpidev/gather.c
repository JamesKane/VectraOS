// SPDX-License-Identifier: BSD-2-Clause
// Walking the namespace and saying what each device is (M06-1 §3.3, §4.2).
#include <acpidev/acpidev.h>
#include <aml/aml.h>
#include <rt/string.h>

struct writer {
    struct aml *a;
    uint8_t *out;
    size_t size, used;
    uint32_t count, flags;
};

// One record as it is built.
struct draft {
    struct acpidev_record r;
    struct acpidev_resource resource[ACPIDEV_RESOURCES];
    char text[ACPIDEV_PROPERTY_BYTES];
    bool cut;
};

static uint64_t le(const uint8_t *p, unsigned bytes)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < bytes; i++)
        v |= (uint64_t)p[i] << 8 * i;
    return v;
}

// ---- text ----

static void put(struct draft *d, const char *s, size_t n)
{
    if (n > sizeof d->text - d->r.property_bytes) {
        d->cut = true;
        return;
    }
    memcpy(d->text + d->r.property_bytes, s, n);
    d->r.property_bytes += (uint32_t)n;
}

static void put_text(struct draft *d, const char *s)
{
    put(d, s, strlen(s));
}

// A string of a table's, as one line's word or quoted value.
static void put_clean(struct draft *d, const uint8_t *s, uint32_t n)
{
    for (uint32_t i = 0; i < n && !d->cut; i++) {
        const char c = s[i] >= 0x20 && s[i] < 0x7f && s[i] != '\'' ? (char)s[i] : '?';
        put(d, &c, 1);
    }
}

static void put_hex(struct draft *d, uint64_t v)
{
    char s[18] = "0x";
    unsigned digits = 1;
    while (digits < 16 && v >> 4 * digits)
        digits++;
    for (unsigned i = 0; i < digits; i++)
        s[2 + i] = "0123456789abcdef"[v >> 4 * (digits - 1 - i) & 15];
    put(d, s, 2 + digits);
}

static void put_value(struct writer *w, struct draft *d, const struct aml_value *v, unsigned depth)
{
    switch (v->type) {
    case AML_INTEGER:
        put_hex(d, v->u.integer);
        break;
    case AML_STRING:
        put_text(d, "'");
        put_clean(d, v->u.bytes, v->length);
        put_text(d, "'");
        break;
    case AML_PATH: {
        const struct aml_node *n = aml_resolve(w->a, v);
        char path[ACPIDEV_PATH];
        if (n && aml_node_path(n, path, sizeof path))
            put_text(d, path);
        else
            put_text(d, "?"); // nothing has the name
        break;
    }
    case AML_PACKAGE:
        put_text(d, "(");
        for (uint32_t i = 0; i < v->length && depth < 4 && !d->cut; i++) {
            if (i)
                put_text(d, " ");
            put_value(w, d, &v->u.elements[i], depth + 1);
        }
        put_text(d, ")");
        break;
    default:
        put_text(d, "?");
        break;
    }
}

// ---- objects ----

static bool evaluate(struct writer *w, struct aml_node *device, const char *name,
                     struct aml_value *out, bool *failed)
{
    struct aml_node *n = aml_find(w->a, device, name);
    if (!n)
        return false;
    if (aml_eval(w->a, n, nullptr, 0, out) != AML_OK) {
        if (failed)
            *failed = true;
        return false;
    }
    return true;
}

// A _HID or _CID: a string, or an EISA id (ACPI §19.3.4).
static bool id_text(const struct aml_value *v, char out[ACPIDEV_ID])
{
    if (v->type == AML_STRING && v->length && v->length < ACPIDEV_ID) {
        for (uint32_t i = 0; i < v->length; i++)
            out[i] = v->u.bytes[i] > 0x20 && v->u.bytes[i] < 0x7f ? (char)v->u.bytes[i] : '?';
        out[v->length] = 0;
        return true;
    }
    if (v->type != AML_INTEGER)
        return false;
    uint32_t id = (uint32_t)v->u.integer;
    uint8_t b0 = (uint8_t)id, b1 = (uint8_t)(id >> 8), b2 = (uint8_t)(id >> 16),
            b3 = (uint8_t)(id >> 24);
    static const char hex[] = "0123456789ABCDEF";
    out[0] = (char)(0x40 + ((b0 >> 2) & 31));
    out[1] = (char)(0x40 + ((b0 & 3) << 3 | b1 >> 5));
    out[2] = (char)(0x40 + (b1 & 31));
    out[3] = hex[b2 >> 4];
    out[4] = hex[b2 & 15];
    out[5] = hex[b3 >> 4];
    out[6] = hex[b3 & 15];
    out[7] = 0;
    return true;
}

static void add(struct draft *d, enum acpidev_kind kind, uint8_t flags, uint64_t base,
                uint64_t length, uint64_t translation)
{
    if (d->r.resources == ACPIDEV_RESOURCES) {
        d->cut = true;
        return;
    }
    d->resource[d->r.resources++] = (struct acpidev_resource){
        .kind = kind, .flags = flags, .base = base, .length = length, .translation = translation};
}

// An address space descriptor (ACPI §6.4.3.5): fields of width bytes from at.
static bool address_space(struct draft *d, const uint8_t *p, size_t n, size_t at, unsigned width)
{
    if (n < 3 || n < at + 5 * (size_t)width)
        return false;
    uint8_t type = p[0];
    if (type > 2) {
        d->r.skipped++;
        return true;
    }
    uint8_t flags = p[1] & 1 ? 0 : ACPIDEV_PRODUCED;
    uint64_t min = le(p + at + width, width), translation = le(p + at + 3 * width, width),
             length = le(p + at + 4 * width, width);
    add(d,
        type == 0   ? ACPIDEV_MEMORY
        : type == 1 ? ACPIDEV_IO
                    : ACPIDEV_BUS,
        flags, min, length, translation);
    return true;
}

// The descriptors of a _CRS (ACPI §6.4). False: it does not parse.
static bool resources(struct draft *d, const uint8_t *p, size_t size)
{
    size_t at = 0;
    while (at < size) {
        uint8_t tag = p[at];
        size_t n, head;
        if (tag & 0x80) {
            if (size - at < 3)
                return false;
            n = (size_t)le(p + at + 1, 2);
            head = 3;
        } else {
            n = tag & 7;
            head = 1;
        }
        if (n > size - at - head)
            return false;
        const uint8_t *b = p + at + head;
        if (tag & 0x80) {
            switch (tag & 0x7f) {
            case 0x05: // 32-bit memory range
                if (n < 17)
                    return false;
                add(d, ACPIDEV_MEMORY, 0, le(b + 1, 4), le(b + 13, 4), 0);
                break;
            case 0x06: // 32-bit fixed memory
                if (n < 9)
                    return false;
                add(d, ACPIDEV_MEMORY, 0, le(b + 1, 4), le(b + 5, 4), 0);
                break;
            case 0x07:
                if (!address_space(d, b, n, 3, 4))
                    return false;
                break;
            case 0x08:
                if (!address_space(d, b, n, 3, 2))
                    return false;
                break;
            case 0x0a:
                if (!address_space(d, b, n, 3, 8))
                    return false;
                break;
            case 0x0b: // extended: a revision byte after the flags
                if (!address_space(d, b, n, 5, 8))
                    return false;
                break;
            case 0x09: // extended interrupt
                if (n < 2 || n < 2 + 4u * b[1])
                    return false;
                for (unsigned i = 0; i < b[1]; i++) {
                    uint8_t flags = (b[0] & 2 ? 0 : ACPIDEV_LEVEL) | (b[0] & 4 ? ACPIDEV_LOW : 0) |
                                    (b[0] & 8 ? ACPIDEV_SHARED : 0);
                    add(d, ACPIDEV_IRQ, flags, le(b + 2 + 4 * i, 4), 1, 0);
                }
                break;
            default:
                d->r.skipped++;
                break;
            }
        } else {
            switch (tag >> 3) {
            case 0x04: // IRQ
                if (n < 2)
                    return false;
                for (unsigned i = 0; i < 16; i++)
                    if (le(b, 2) >> i & 1)
                        add(d, ACPIDEV_IRQ,
                            n < 3 ? 0
                                  : (b[2] & 1 ? 0 : ACPIDEV_LEVEL) | (b[2] & 8 ? ACPIDEV_LOW : 0) |
                                        (b[2] & 16 ? ACPIDEV_SHARED : 0),
                            i, 1, 0);
                break;
            case 0x08: // I/O ports
                if (n < 7)
                    return false;
                add(d, ACPIDEV_IO, 0, le(b + 1, 2), b[6], 0);
                break;
            case 0x09: // fixed I/O ports
                if (n < 3)
                    return false;
                add(d, ACPIDEV_IO, 0, le(b, 2), b[2], 0);
                break;
            case 0x0f: // the end
                return true;
            default:
                d->r.skipped++;
                break;
            }
        }
        at += head + n;
    }
    return true;
}

// _DSD's device properties (UUID daffd814-6eba-4d8c-8a91-bc9bbf4aa301).
static void properties(struct writer *w, struct draft *d, const struct aml_value *dsd)
{
    static const uint8_t uuid[16] = {0x14, 0xd8, 0xff, 0xda, 0xba, 0x6e, 0x8c, 0x4d,
                                     0x8a, 0x91, 0xbc, 0x9b, 0xbf, 0x4a, 0xa3, 0x01};
    if (dsd->type != AML_PACKAGE)
        return;
    unsigned count = 0;
    for (uint32_t i = 0; i + 1 < dsd->length; i += 2) {
        const struct aml_value *id = &dsd->u.elements[i], *set = &dsd->u.elements[i + 1];
        if (id->type != AML_BUFFER || id->length != 16 || memcmp(id->u.bytes, uuid, 16) != 0 ||
            set->type != AML_PACKAGE)
            continue;
        for (uint32_t k = 0; k < set->length; k++) {
            const struct aml_value *pair = &set->u.elements[k];
            if (pair->type != AML_PACKAGE || pair->length != 2 ||
                pair->u.elements[0].type != AML_STRING)
                continue;
            if (count++ == ACPIDEV_PROPERTIES) {
                d->cut = true;
                return;
            }
            uint32_t before = d->r.property_bytes;
            put_clean(d, pair->u.elements[0].u.bytes, pair->u.elements[0].length);
            put_text(d, " ");
            put_value(w, d, &pair->u.elements[1], 0);
            put_text(d, "\n");
            // Whole lines or nothing.
            if (d->cut) {
                d->r.property_bytes = before;
                return;
            }
        }
    }
}

// ---- a device ----

static void describe(struct writer *w, struct aml_node *n, struct draft *d, int coherent)
{
    struct acpidev_record *r = &d->r;
    struct aml_value v;
    if (evaluate(w, n, "_HID", &v, nullptr))
        (void)id_text(&v, r->hid);
    unsigned cids = 0;
    if (evaluate(w, n, "_CID", &v, nullptr)) {
        if (v.type == AML_PACKAGE) {
            for (uint32_t i = 0; i < v.length && cids < ACPIDEV_CIDS; i++)
                cids += id_text(&v.u.elements[i], r->cid[cids]);
        } else {
            cids += id_text(&v, r->cid[0]);
        }
    }
    bool host = !strcmp(r->hid, "PNP0A08");
    for (unsigned i = 0; i < cids; i++)
        host |= !strcmp(r->cid[i], "PNP0A08");
    r->flags |= host ? ACPIDEV_HOST : 0;
    if (evaluate(w, n, "_UID", &v, nullptr)) {
        if (v.type == AML_STRING && v.length < ACPIDEV_ID) {
            (void)id_text(&v, r->uid);
        } else if (v.type == AML_INTEGER) {
            char digits[ACPIDEV_ID];
            unsigned count = 0;
            uint64_t u = v.u.integer;
            do {
                digits[count++] = (char)('0' + u % 10);
                u /= 10;
            } while (u && count < ACPIDEV_ID - 1);
            for (unsigned i = 0; i < count; i++)
                r->uid[i] = digits[count - 1 - i];
        }
    }
    if (evaluate(w, n, "_ADR", &v, nullptr) && v.type == AML_INTEGER) {
        r->adr = v.u.integer;
        r->flags |= ACPIDEV_HAS_ADR;
    }
    // Absent, both are 0.
    bool failed = false;
    if (evaluate(w, n, "_SEG", &v, &failed) && v.type == AML_INTEGER)
        r->seg = (uint32_t)v.u.integer;
    if (evaluate(w, n, "_BBN", &v, &failed) && v.type == AML_INTEGER)
        r->bbn = (uint32_t)v.u.integer;
    if (failed)
        r->flags |= ACPIDEV_BUS_UNKNOWN;
    if (coherent >= 0)
        r->flags |= ACPIDEV_COHERENT_KNOWN | (coherent ? ACPIDEV_COHERENT : 0);
    failed = false;
    if (evaluate(w, n, "_CRS", &v, &failed)) {
        if (v.type != AML_BUFFER || !resources(d, v.u.bytes, v.length))
            r->flags |= ACPIDEV_CRS_FAILED;
    } else if (failed) {
        r->flags |= ACPIDEV_CRS_FAILED;
    }
    if (evaluate(w, n, "_DSD", &v, nullptr))
        properties(w, d, &v);
}

static void emit(struct writer *w, struct draft *d)
{
    struct acpidev_record *r = &d->r;
    size_t body = sizeof *r + r->resources * sizeof d->resource[0] + r->property_bytes;
    size_t length = (body + 7) & ~(size_t)7;
    uint32_t lost =
        r->flags & ACPIDEV_HOST ? ACPIDEV_TRUNCATED | ACPIDEV_HOST_LOST : ACPIDEV_TRUNCATED;
    if (d->cut)
        w->flags |= lost;
    if (w->count == ACPIDEV_RECORDS || length > w->size - w->used) {
        w->flags |= lost;
        return;
    }
    r->length = (uint32_t)length;
    uint8_t *at = w->out + w->used;
    memset(at, 0, length);
    memcpy(at, r, sizeof *r);
    memcpy(at + sizeof *r, d->resource, r->resources * sizeof d->resource[0]);
    memcpy(at + sizeof *r + r->resources * sizeof d->resource[0], d->text, r->property_bytes);
    w->used += length;
    w->count++;
}

// The depth is the namespace's, bounded (§6).
static void walk(struct writer *w, struct aml_node *at, int coherent)
{
    static struct draft draft; // one at a time: emitted before its children
    for (struct aml_node *n = aml_child(at, nullptr); n; n = aml_child(at, n)) {
        if (!aml_is_device(n)) {
            walk(w, n, coherent);
            continue;
        }
        struct aml_value v;
        int here = coherent;
        if (evaluate(w, n, "_CCA", &v, nullptr) && v.type == AML_INTEGER)
            here = v.u.integer != 0;
        bool failed = false;
        uint32_t status = 0x0f;
        if (evaluate(w, n, "_STA", &v, &failed) && v.type == AML_INTEGER)
            status = (uint32_t)v.u.integer;
        if (aml_find(w->a, n, "_HID") || aml_find(w->a, n, "_ADR")) {
            draft = (struct draft){.r = {.status = status}};
            if (failed)
                draft.r.flags |= ACPIDEV_STATUS_UNKNOWN;
            if (aml_node_path(n, draft.r.path, sizeof draft.r.path)) {
                describe(w, n, &draft, here);
                // A host bridge that was not read in full, or may be missing
                // something, says nothing of the whole.
                if (draft.r.flags & ACPIDEV_HOST &&
                    (aml_skipped_under(w->a, n) ||
                     draft.r.flags & (ACPIDEV_CRS_FAILED | ACPIDEV_BUS_UNKNOWN)))
                    w->flags &= ~(uint32_t)ACPIDEV_COMPLETE;
                emit(w, &draft);
            } else {
                w->flags |= ACPIDEV_TRUNCATED | ACPIDEV_HOST_LOST;
            }
        }
        // Neither present nor functioning: nothing below it is (ACPI §6.3.7).
        if (failed || status & 9)
            walk(w, n, here);
    }
}

size_t acpidev_gather(struct aml *a, bool loaded, void *out, size_t size)
{
    if (size < sizeof(struct acpidev_header))
        return 0;
    struct writer w = {.a = a,
                       .out = out,
                       .size = size,
                       .used = sizeof(struct acpidev_header),
                       .flags = loaded ? ACPIDEV_COMPLETE : 0};
    struct aml_node *sb = aml_find(a, nullptr, "\\_SB");
    if (sb)
        walk(&w, sb, -1);
    const struct acpidev_header h = {
        .magic = ACPIDEV_MAGIC, .count = w.count, .flags = w.flags, .bytes = (uint32_t)w.used};
    memcpy(out, &h, sizeof h);
    return w.used;
}
