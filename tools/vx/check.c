// SPDX-License-Identifier: BSD-2-Clause
// Style checks. They report; no build depends on them (decision 14).
#include <ifhash/ifhash.h>
#include "vx.h"

static void sources(struct list *out)
{
    static const char *const suffixes[] = {".c", ".h", ".S"};
    static const char *const tops[] = {"tools", "lib",      "tests",   "boot", "kernel",
                                       "sys",   "services", "drivers", "apps"};
    for (size_t t = 0; t < sizeof tops / sizeof *tops; t++) {
        for (size_t s = 0; s < 3; s++) {
            struct list found = {};
            find_files(&found, tops[t], suffixes[s]);
            for (size_t i = 0; i < found.n; i++)
                push(out, fmt("%s/%s", tops[t], found.v[i]));
        }
    }
}

// long on its own is 32 bits on the efi targets and 64 elsewhere.
static int longs(const char *path, const char *text, size_t size)
{
    int found = 0;
    struct pp_lexer l;
    pp_open(&l, text, size, xalloc(size));
    struct pp_token before = {}, t = pp_next(&l);
    for (; t.kind != PP_EOF; before = t, t = pp_next(&l)) {
        if (t.kind != PP_IDENTIFIER || t.length != 4 || memcmp(t.text, "long", 4))
            continue;
        struct pp_lexer ahead = l;
        struct pp_token after = pp_next(&ahead);
        bool pair = (before.length == 4 && !memcmp(before.text, "long", 4)) ||
                    (after.length == 4 && !memcmp(after.text, "long", 4));
        if (pair)
            continue;
        const char *line = text;
        for (unsigned n = 1; n < t.line && line; n++) {
            line = strchr(line, '\n');
            line = line ? line + 1 : nullptr;
        }
        const char *allow = line ? strstr(line, "vx-allow: long") : nullptr;
        if (allow && allow < line + strcspn(line, "\n"))
            continue;
        printf("%s:%u: long\n", path, t.line);
        found++;
    }
    return found;
}

int check(struct config *c)
{
    struct list files = {};
    sources(&files);
    int problems = 0;
    struct list format = {};
    push(&format, c->tools.format);
    push(&format, "--dry-run");
    push(&format, "-Werror");
    push(&format, "--ferror-limit=3");
    for (size_t i = 0; i < files.n; i++) {
        const char *path = files.v[i];
        size_t size, n = strlen(path);
        char *text = read_file(path, &size);
        if (!text)
            die("cannot read %s", path);
        static const char spdx[] = "// SPDX-License-Identifier: BSD-2-Clause\n";
        if (strncmp(text, spdx, sizeof spdx - 1)) {
            printf("%s:1: no SPDX line\n", path);
            problems++;
        }
        if (strcmp(path + n - 2, ".S")) {
            push(&format, path);
            if (strncmp(path, "tools/vx/", 9))
                problems += longs(path, text, size);
        }
        free(text);
    }
    int status = 0, pid = spawn(format.v, -1, -1);
    while (wait_any(&status) != pid)
        ;
    if (status || problems) {
        printf("vx: check found problems\n");
        return 1;
    }
    printf("vx: check passed, %zu files\n", files.n);
    return 0;
}
