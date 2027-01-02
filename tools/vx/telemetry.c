// SPDX-License-Identifier: BSD-2-Clause
#include <fnmatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "telemetry.h"

// The counting rule. The first pattern that matches wins, and "*" crosses "/".
// A new library needs a line here; a new program under sys/, services/, apps/
// or drivers/ does not.
static const struct rule {
    const char *pattern;
    enum tm_group group;
} rules[] = {
    // Tests, models and host mocks, wherever they are.
    {"*/test_*", TM_TESTS},
    {"*/host/*", TM_TESTS},
    {"tests/*", TM_TESTS},
    {"lib/check/*", TM_TESTS},
    {"lib/sysfake/*", TM_TESTS},

    {"kernel/*", TM_KERNEL},
    {"drivers/*", TM_DRIVERS},
    {"lib/drv/*", TM_DRIVERS},
    {"lib/drvvirtio/*", TM_DRIVERS},
    {"lib/drvhost/*", TM_DRIVERS},
    {"lib/claim/*", TM_DRIVERS},
    {"lib/virtio/*", TM_DRIVERS},
    {"lib/trace/*", TM_USERLAND},
    {"lib/drvclass/*", TM_DRIVERS},
    {"lib/nvmecore/*", TM_DRIVERS},

    {"sys/*", TM_USERLAND},
    {"services/*", TM_USERLAND},
    {"apps/*", TM_USERLAND},
    {"lib/acpidev/*", TM_USERLAND},
    {"lib/aml/*", TM_USERLAND},
    {"lib/crashlog/*", TM_USERLAND},
    {"lib/grants/*", TM_USERLAND},
    {"lib/launch/*", TM_USERLAND},
    {"lib/ld/*", TM_USERLAND},
    {"lib/ldabi/*", TM_USERLAND},
    {"lib/manifest/*", TM_USERLAND},
    {"lib/bootstart/*", TM_USERLAND},
    {"lib/devrec/*", TM_USERLAND},
    {"lib/dispatch/*", TM_USERLAND},
    {"lib/nodeserve/*", TM_USERLAND},
    {"lib/ns/*", TM_USERLAND},
    {"lib/pci/*", TM_USERLAND},
    {"lib/queue/*", TM_USERLAND},
    {"lib/session/*", TM_USERLAND},
    {"lib/node/*", TM_USERLAND},
    {"lib/port/*", TM_USERLAND},
    {"lib/ringbell/*", TM_USERLAND},
    {"lib/super/*", TM_USERLAND},
    {"lib/sys/*", TM_USERLAND},
    {"lib/urt/*", TM_USERLAND},
    {"lib/wire/*", TM_USERLAND},
    {"lib/authik/*", TM_USERLAND},
    {"lib/crypto/*", TM_USERLAND},
    {"lib/dns/*", TM_USERLAND},
    {"lib/espcore/*", TM_USERLAND},
    {"lib/fat32/*", TM_USERLAND},
    {"lib/gateconn/*", TM_USERLAND},
    {"lib/gatepolicy/*", TM_USERLAND},
    {"lib/gatewire/*", TM_USERLAND},
    {"lib/inet/*", TM_USERLAND},
    {"lib/ndbfile/*", TM_USERLAND},
    {"lib/nineclient/*", TM_USERLAND},
    {"lib/nineexport/*", TM_USERLAND},
    {"lib/nineimport/*", TM_USERLAND},
    {"lib/ninep/*", TM_USERLAND},
    {"lib/noise/*", TM_USERLAND},
    {"lib/pushcheck/*", TM_USERLAND},
    {"lib/pushwire/*", TM_USERLAND},

    {"boot/*", TM_SHARED},
    {"lib/acpi/*", TM_SHARED},
    {"lib/bootimg/*", TM_SHARED},
    {"lib/efi/*", TM_SHARED},
    {"lib/elf/*", TM_SHARED},
    {"lib/handoff/*", TM_SHARED},
    {"lib/ring/*", TM_SHARED},
    {"lib/rt/*", TM_SHARED},
    {"lib/sha256/*", TM_SHARED},
    {"lib/slot/*", TM_SHARED},
    {"lib/textrec/*", TM_SHARED},

    // vx and the libraries that are built for the host alone.
    {"tools/vx/*", TM_VX},
    {"lib/idl/*", TM_VX},
    {"lib/ifhash/*", TM_VX},
    {"lib/image/*", TM_VX},
    {"lib/modfile/*", TM_VX},
    {"lib/remoteset/*", TM_VX},
};

enum tm_group tm_classify(const char *path)
{
    // Counted (.def and .idl are interfaces written by hand); and languages the
    // rule has no answer for, which must not pass unnoticed. Shell scripts are
    // not counted, as ./vx is not. The model tables (.inc) are part of the host
    // mocks and are not counted either, so one anywhere else is an error.
    static const char *const counted[] = {".c", ".h", ".S", ".def", ".idl"};
    static const char *const other[] = {".s", ".asm", ".cc", ".cpp", ".hpp", ".rs", ".py"};
    const char *dot = strrchr(path, '.');
    if (!dot)
        return TM_NOT_SOURCE;
    // The scripts that write a library's test vectors are run by hand: no part
    // of what is built, like any shell script.
    if (!fnmatch("lib/*/gen_vectors.py", path, 0))
        return TM_NOT_SOURCE;
    // Generated files, and the scripts that write them, are not written code.
    static const char *const made[] = {"drivers/rge/gencode.py", "drivers/rge/code.c",
                                       "lib/aml/fixtures/fixtures.h"};
    for (size_t i = 0; i < sizeof made / sizeof *made; i++) {
        if (!strcmp(path, made[i]))
            return TM_NOT_SOURCE;
    }
    if (!strcmp(dot, ".inc"))
        return strstr(path, "/host/") ? TM_NOT_SOURCE : TM_UNKNOWN;
    for (size_t i = 0; i < sizeof other / sizeof *other; i++) {
        if (!strcmp(dot, other[i]))
            return TM_UNKNOWN;
    }
    size_t i = 0;
    while (i < sizeof counted / sizeof *counted && strcmp(dot, counted[i]))
        i++;
    if (i == sizeof counted / sizeof *counted)
        return TM_NOT_SOURCE;
    for (size_t r = 0; r < sizeof rules / sizeof *rules; r++) {
        if (!fnmatch(rules[r].pattern, path, 0))
            return rules[r].group;
    }
    return TM_UNKNOWN;
}

size_t tm_delivered(const struct tm_counts *c)
{
    return c->lines[TM_KERNEL] + c->lines[TM_DRIVERS] + c->lines[TM_USERLAND];
}

size_t tm_total(const struct tm_counts *c)
{
    size_t n = 0;
    for (int g = 0; g < TM_GROUPS; g++)
        n += c->lines[g];
    return n;
}

const char *tm_number(char (*out)[32], size_t n)
{
    char digits[32];
    int length = snprintf(digits, sizeof digits, "%zu", n);
    char *to = *out;
    for (int i = 0; i < length; i++) {
        if (i && !((length - i) % 3))
            *to++ = ',';
        *to++ = digits[i];
    }
    *to = '\0';
    return *out;
}

#define NUMBER "0123456789,"
#define DECIMAL "0123456789."
#define HEX "0123456789abcdef"

// One value to replace: the run of `set` between `before` and `after`, which a
// region must hold exactly once. All else in the region is the page's owner's.
struct slot {
    const char *region, *before, *set, *after;
    char value[32];
};

struct span {
    size_t at, length;
    const char *value;
};

static char problem[160];

static const char *wrong(const char *what, const char *region, const char *detail)
{
    snprintf(problem, sizeof problem, "marker vxc:%s: %s%s", region, what, detail);
    return problem;
}

// The only occurrence of text in [from, to), or nullptr.
static const char *only(const char *from, const char *to, const char *text)
{
    const char *found = strstr(from, text);
    if (!found || found >= to)
        return nullptr;
    const char *again = strstr(found + 1, text);
    return again && again < to ? nullptr : found;
}

static const char *find_slot(const char *page, const struct slot *s, struct span *out)
{
    char begin[48], end[48];
    snprintf(begin, sizeof begin, "<!-- vxc:%s -->", s->region);
    snprintf(end, sizeof end, "<!-- /vxc:%s -->", s->region);
    const char *stop = page + strlen(page);
    const char *from = only(page, stop, begin), *to = only(page, stop, end);
    if (!from || !to || to < from)
        return wrong("want one opening and one closing comment", s->region, "");
    from += strlen(begin);

    int found = 0;
    for (const char *p = from; p < to;) {
        size_t before = strlen(s->before);
        if (strncmp(p, s->before, before)) {
            p++;
            continue;
        }
        const char *value = p + before;
        size_t length = strspn(value, s->set);
        if (length && !strncmp(value + length, s->after, strlen(s->after))) {
            *out = (struct span){(size_t)(value - page), length, s->value};
            found++;
            p = value + length; // a run is taken whole, never its tail
        } else {
            p++;
        }
    }
    if (found != 1)
        return wrong(found ? "more than one place for " : "no place for ", s->region,
                     *s->before ? s->before : s->after);
    return nullptr;
}

static int by_place(const void *a, const void *b)
{
    size_t x = ((const struct span *)a)->at, y = ((const struct span *)b)->at;
    return (x > y) - (x < y);
}

#define SET(slot, ...) snprintf((slot).value, sizeof(slot).value, __VA_ARGS__)

const char *tm_rewrite(const char *page, const struct tm_counts *c, const char *commit, char **out)
{
    static const struct {
        const char *region;
        enum tm_group group;
    } cards[] = {{"kernel", TM_KERNEL}, {"drivers", TM_DRIVERS}, {"userland", TM_USERLAND}};

    struct slot slots[32];
    size_t n = 0, delivered = tm_delivered(c);
    char number[32];

    slots[n] = (struct slot){"note", "commit ", HEX, ",", ""};
    SET(slots[n++], "%s", commit);
    slots[n] = (struct slot){"head", "accent-cyan\">", NUMBER, " LOC", ""};
    SET(slots[n++], "%s", tm_number(&number, delivered));
    slots[n] = (struct slot){"head", "&middot; ", HEX, "</span>", ""};
    SET(slots[n++], "%s", commit);

    for (size_t i = 0; i < sizeof cards / sizeof *cards; i++) {
        const char *r = cards[i].region;
        size_t lines = c->lines[cards[i].group];
        double share = delivered ? 100.0 * (double)lines / (double)delivered : 0;
        slots[n] = (struct slot){r, "loc-value\">", NUMBER, " <span", ""};
        SET(slots[n++], "%s", tm_number(&number, lines));
        slots[n] = (struct slot){r, "aria-valuemax=\"", NUMBER, "\"", ""};
        SET(slots[n++], "%zu", delivered);
        slots[n] = (struct slot){r, "aria-valuenow=\"", NUMBER, "\"", ""};
        SET(slots[n++], "%zu", lines);
        slots[n] = (struct slot){r, "--pct: ", DECIMAL, "%", ""};
        if (lines)
            SET(slots[n++], "%.1f", share);
        else
            SET(slots[n++], "0");
        slots[n] = (struct slot){r, "loc-pct\">", DECIMAL, "%", ""};
        SET(slots[n++], "%.1f", share);
        slots[n] = (struct slot){r, "", NUMBER, " file", ""};
        SET(slots[n++], "%s", tm_number(&number, c->files[cards[i].group]));
    }

    const struct {
        const char *before, *after;
        size_t lines;
    } foot[] = {
        {"BOOT + SHARED:</span> <span class=\"v\">", "<", c->lines[TM_SHARED]},
        {"TESTS + MODELS:</span> <span class=\"v\">", "<", c->lines[TM_TESTS]},
        {"HOST VX:</span> <span class=\"v\">", "<", c->lines[TM_VX]},
        {"v-bright\">", " LOC", tm_total(c)},
    };
    for (size_t i = 0; i < sizeof foot / sizeof *foot; i++) {
        slots[n] = (struct slot){"foot", foot[i].before, NUMBER, foot[i].after, ""};
        SET(slots[n++], "%s", tm_number(&number, foot[i].lines));
    }

    struct span spans[32];
    size_t size = strlen(page) + 1;
    for (size_t i = 0; i < n; i++) {
        const char *error = find_slot(page, &slots[i], &spans[i]);
        if (error)
            return error;
        size += strlen(spans[i].value);
    }
    qsort(spans, n, sizeof *spans, by_place);

    char *to = malloc(size);
    if (!to)
        return "out of memory";
    *out = to;
    size_t done = 0;
    for (size_t i = 0; i < n; i++) {
        if (spans[i].at < done) {
            free(*out);
            return "the vxc: marker regions overlap";
        }
        memcpy(to, page + done, spans[i].at - done);
        to += spans[i].at - done;
        to = stpcpy(to, spans[i].value);
        done = spans[i].at + spans[i].length;
    }
    strcpy(to, page + done);
    return nullptr;
}
