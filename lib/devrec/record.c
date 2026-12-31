// SPDX-License-Identifier: BSD-2-Clause
#include <devrec/devrec.h>
#include <rt/string.h>
#include <textrec/textrec.h>

static bool is(const struct textrec_word *w, const char *s)
{
    size_t n = strlen(s);
    return w->length == n && !memcmp(w->text, s, n);
}

// A name that may be a file's.
static bool plain(const struct textrec_word *w)
{
    for (size_t i = 0; i < w->length; i++)
        if (w->text[i] == '/' || !w->text[i])
            return false;
    return w->length <= DEVREC_NAME_MAX;
}

// Exactly digits hex digits at text.
static bool hex(const char *text, unsigned digits, uint32_t *out)
{
    uint32_t v = 0;
    for (unsigned i = 0; i < digits; i++) {
        char c = text[i];
        uint32_t d = c >= '0' && c <= '9'   ? (uint32_t)(c - '0')
                     : c >= 'a' && c <= 'f' ? (uint32_t)(c - 'a' + 10)
                                            : 16;
        if (d == 16)
            return false;
        v = v << 4 | d;
    }
    *out = v;
    return true;
}

static bool number(const struct textrec_word *w, unsigned max, unsigned *out)
{
    unsigned v = 0;
    for (size_t i = 0; i < w->length; i++) {
        if (w->text[i] < '0' || w->text[i] > '9')
            return false;
        v = v * 10 + (unsigned)(w->text[i] - '0');
        if (v > max)
            return false;
    }
    *out = v;
    return v;
}

static const char *parse_rule(struct devrec_rule *r, const struct textrec_word *kind,
                              const struct textrec_word *value)
{
    uint32_t a, b, c;
    const char *t = value->text;
    if (is(kind, "pci")) {
        r->kind = DEVREC_PCI;
        if (value->length != 9 || t[4] != ':' || !hex(t, 4, &a) || !hex(t + 5, 4, &b))
            return "pci wants vvvv:dddd";
        r->vendor = (uint16_t)a;
        r->device = (uint16_t)b;
    } else if (is(kind, "pci-class")) {
        r->kind = DEVREC_PCI_CLASS;
        if ((value->length != 5 && value->length != 8) || t[2] != '.' || !hex(t, 2, &a) ||
            !hex(t + 3, 2, &b))
            return "pci-class wants cc.ss or cc.ss.pp";
        c = 0x100;
        if (value->length == 8 && (t[5] != '.' || !hex(t + 6, 2, &c)))
            return "pci-class wants cc.ss or cc.ss.pp";
        r->class_code = (uint8_t)a;
        r->subclass = (uint8_t)b;
        r->progif = (uint16_t)c;
    } else {
        if (is(kind, "acpi"))
            r->kind = DEVREC_ACPI;
        else if (is(kind, "acpi-compatible"))
            r->kind = DEVREC_ACPI_COMPATIBLE;
        else if (is(kind, "dt"))
            r->kind = DEVREC_DT;
        else
            return "an unknown kind of match";
        r->text = value->text;
    }
    return nullptr;
}

// What is wrong with the line, or null.
static const char *directive(struct devrec *d, struct textrec *r, const struct textrec_word *word)
{
    struct textrec_word v = {}, w = {}, extra;
    bool has_v = textrec_next(r, &v) == TEXTREC_OK;
    // Refused until something acts on it: a record that asks and is not heeded
    // would bind a device its writer meant to be held back.
    if (is(word, "needs") || is(word, "own-mmu"))
        return "not supported yet";
    if (is(word, "fallback")) {
        if (has_v)
            return "it takes no word";
        d->fallback = true;
        return nullptr;
    }
    if (!has_v || !v.length)
        return "a word is missing";
    bool has_w = is(word, "match");
    if (has_w && textrec_next(r, &w) != TEXTREC_OK)
        return "a word is missing";
    if (textrec_next(r, &extra) != TEXTREC_END)
        return "a word too many";
    if (is(word, "driver") || is(word, "leave")) {
        if (d->name)
            return "a second driver or leave";
        if (!plain(&v))
            return "a bad name";
        d->name = v.text;
        d->leave = is(word, "leave");
    } else if (is(word, "class")) {
        if (d->cls || !plain(&v))
            return "a bad class";
        d->cls = v.text;
    } else if (is(word, "describe") || is(word, "reason")) {
        d->describe = v.text;
    } else if (is(word, "match")) {
        if (d->rules == DEVREC_RULES_MAX)
            return "too many match lines";
        return parse_rule(&d->rule[d->rules++], &v, &w);
    } else if (is(word, "dma-bits")) {
        // A narrower reach is not applied to the stream yet.
        if (!number(&v, 64, &d->dma_bits) || d->dma_bits != 64)
            return "only dma-bits 64 is supported yet";
    } else if (is(word, "priority")) {
        if (!number(&v, 63, &d->priority))
            return "a bad priority";
    } else if (!is(word, "firmware")) { // read by its step
        return "an unknown directive";
    }
    return nullptr;
}

bool devrec_parse(struct devrec *out, const char *text, size_t length, char *scratch,
                  struct devrec_error *error)
{
    *out = (struct devrec){};
    struct textrec r;
    textrec_open(&r, text, length, scratch);
    enum textrec_status status;
    const char *why = nullptr;
    while (!why && (status = textrec_line(&r)) == TEXTREC_OK) {
        struct textrec_word word;
        if (textrec_next(&r, &word) != TEXTREC_OK) {
            why = "an open quote";
            break;
        }
        why = directive(out, &r, &word);
    }
    if (!why && status != TEXTREC_END)
        why = "an open quote";
    if (!why && (!out->name || !out->rules))
        why = "no driver or leave, or no match";
    if (!why && !out->leave && !out->cls)
        why = "no class";
    if (why && error)
        *error = (struct devrec_error){r.line, why};
    return !why;
}

static bool same_rule(const struct devrec_rule *a, const struct devrec_rule *b)
{
    if (a->kind != b->kind || a->vendor != b->vendor || a->device != b->device ||
        a->class_code != b->class_code || a->subclass != b->subclass || a->progif != b->progif)
        return false;
    return !a->text || !strcmp(a->text, b->text);
}

int devrec_clash(const struct devrec *records, size_t count)
{
    for (size_t i = 1; i < count; i++)
        for (size_t j = 0; j < i; j++)
            for (unsigned a = 0; a < records[i].rules; a++)
                for (unsigned b = 0; b < records[j].rules; b++)
                    if (same_rule(&records[i].rule[a], &records[j].rule[b]))
                        return (int)i;
    return -1;
}

// 0 the exact id, 1 class with progif, 2 class; 3 no match.
static unsigned level(const struct devrec *d, const struct pci_function *f)
{
    unsigned best = 3;
    for (unsigned i = 0; i < d->rules; i++) {
        const struct devrec_rule *r = &d->rule[i];
        unsigned at = 3;
        if (r->kind == DEVREC_PCI && r->vendor == f->vendor && r->device == f->id)
            at = 0;
        else if (r->kind == DEVREC_PCI_CLASS && r->class_code == f->class_code &&
                 r->subclass == f->subclass)
            at = r->progif == 0x100 ? 2 : r->progif == f->progif ? 1 : 3;
        best = at < best ? at : best;
    }
    return best;
}

struct devrec_match devrec_match(const struct devrec *records, size_t count,
                                 const struct pci_function *f)
{
    struct devrec_match m = {DEVREC_NONE, -1, -1};
    unsigned best = UINT32_MAX;
    for (size_t i = 0; i < count; i++) {
        unsigned at = level(&records[i], f);
        if (at == 3)
            continue;
        at += records[i].fallback ? 3 : 0;
        if (at < best) {
            best = at;
            m = (struct devrec_match){records[i].leave ? DEVREC_LEFT : DEVREC_BOUND, (int)i, -1};
        } else if (at == best) {
            m.kind = DEVREC_AMBIGUOUS;
            m.other = (int)i;
        }
    }
    return m;
}
