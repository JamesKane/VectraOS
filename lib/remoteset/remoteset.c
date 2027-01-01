// SPDX-License-Identifier: BSD-2-Clause
#include <bootimg/bootimg.h>
#include <remoteset/remoteset.h>
#include <rt/string.h>

// The list (platform §7.1): the services, and what else a boot image must hold
// for them. The kernel is the slot's own file, and /proc is the launcher's. The
// NIC drivers are QEMU's and each board's: every image holds them all, and one
// with no such card runs none.
#define FILES_OF(name) "bin/" #name, "manifests/" #name,
static const char *const files[] = {"userboot",
                                    "bin/launcher",
                                    "bin/virtio-net",
                                    "drivers/virtio-net",
                                    "bin/rge",
                                    "drivers/rge",
                                    REMOTE_SET_SERVICES(FILES_OF)};
enum { FILES = sizeof files / sizeof *files };

// By the name a manifest uses them by.
#define NAME_OF(name) #name,
static const char *const services[] = {REMOTE_SET_SERVICES(NAME_OF)};
// What the launcher serves itself.
static const char *const launchers[] = {"proc", "srv", "env"};

struct word {
    const char *at;
    size_t n;
};

static bool is(struct word w, const char *text)
{
    return strlen(text) == w.n && !memcmp(w.at, text, w.n);
}

static struct word next(const char **at, const char *end)
{
    while (*at < end && **at == ' ')
        ++*at;
    struct word w = {*at, 0};
    while (*at < end && **at != ' ')
        ++*at, ++w.n;
    return w;
}

static bool member(struct word w)
{
    for (unsigned i = 0; i < sizeof services / sizeof *services; i++)
        if (is(w, services[i]))
            return true;
    for (unsigned i = 0; i < sizeof launchers / sizeof *launchers; i++)
        if (is(w, launchers[i]))
            return true;
    return false;
}

// R4: a `use` or a `mount` that is not optional names a member.
static struct word outside(const char *text, size_t n)
{
    const char *end = text + n;
    while (text < end) {
        const char *eol = text;
        while (eol < end && *eol != '\n')
            eol++;
        const char *at = text;
        struct word verb = next(&at, eol), from = {};
        if (is(verb, "use")) {
            from = next(&at, eol);
        } else if (is(verb, "mount")) {
            (void)next(&at, eol); // where
            from = next(&at, eol);
            size_t k = 0;
            while (k < from.n && from.at[k] != '/')
                k++;
            from.n = k;
        }
        if (from.n && !is(next(&at, eol), "optional") && !member(from))
            return from;
        text = eol + 1;
    }
    return (struct word){};
}

const char *remote_set_member(unsigned i)
{
    return i < FILES ? files[i] : nullptr;
}

static char why[160];

static void add(size_t *n, const char *text, size_t k)
{
    for (size_t i = 0; i < k && *n + 1 < sizeof why; i++)
        why[(*n)++] = text[i];
    why[*n] = '\0';
}

static void words(size_t *n, const char *text)
{
    add(n, text, strlen(text));
}

const char *remote_set_missing(const void *image, size_t size)
{
    struct bootimg_entry e;
    size_t n = 0;
    for (unsigned i = 0; i < FILES; i++) {
        if (!bootimg_find(image, size, files[i], &e)) {
            words(&n, "the boot image lacks ");
            words(&n, files[i]);
            words(&n, ", of the remote set");
            return why;
        }
        if (strncmp(files[i], "manifests/", 10) != 0)
            continue;
        struct word w = outside((const char *)e.data, e.size);
        if (w.n) {
            words(&n, files[i]);
            words(&n, " requires ");
            add(&n, w.at, w.n);
            words(&n, ", which is not of the remote set");
            return why;
        }
    }
    return nullptr;
}
