// SPDX-License-Identifier: BSD-2-Clause
#include <bootimg/bootimg.h>
#include <remoteset/remoteset.h>
#include <stdio.h>
#include <string.h>

static int failures;
#define CHECK(c)                                                                                   \
    do {                                                                                           \
        if (!(c)) {                                                                                \
            printf("%s:%d: %s\n", __FILE__, __LINE__, #c);                                         \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static const char *const names[] = {
    "userboot",      "bin/launcher",       "bin/bootfs",
    "bin/devmgr",    "bin/virtio-net",     "drivers/virtio-net",
    "bin/rge",       "drivers/rge",        "bin/acpid",
    "bin/net",       "bin/factotum",       "bin/gate",
    "bin/log",       "manifests/bootfs",   "manifests/devmgr",
    "manifests/net", "manifests/factotum", "manifests/gate",
    "manifests/log",
};
enum { NAMES = sizeof names / sizeof *names };

// The set, without `skip`, and gate's manifest as given.
static const char *check(const char *skip, const char *gate)
{
    static uint8_t image[1 << 18];
    struct bootimg_file f[NAMES];
    size_t n = 0;
    for (unsigned i = 0; i < NAMES; i++) {
        if (skip && !strcmp(skip, names[i]))
            continue;
        const char *text = !strcmp(names[i], "manifests/gate") ? gate : "service x\n";
        f[n++] = (struct bootimg_file){names[i], text, strlen(text)};
    }
    size_t size = bootimg_write(image, sizeof image, f, n);
    CHECK(size);
    return remote_set_missing(image, size);
}

int main(void)
{
    static const char gate[] = "service gate\nmount /net net\nuse factotum\nuse esp optional\n";
    CHECK(!check(nullptr, gate));
    for (unsigned i = 0; i < NAMES; i++) {
        const char *why = check(names[i], gate);
        CHECK(why && strstr(why, names[i]));
    }
    const char *why = check(nullptr, "service gate\nuse esp\n");
    CHECK(why && strstr(why, "requires esp"));
    why = check(nullptr, "service gate\nmount /v volume/etc\n");
    CHECK(why && strstr(why, "requires volume"));
    CHECK(!check(nullptr, "service gate\nmount /v volume/etc optional\n# use shell\n"));
    CHECK(remote_set_missing("junk", 4));
    printf("%d failures\n", failures);
    return failures ? 1 : 0;
}
