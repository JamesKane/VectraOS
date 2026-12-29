// SPDX-License-Identifier: BSD-2-Clause
// vx telemetry. It counts what is committed, so that the hash it shows names
// exactly the lines it counted; uncommitted files are reported, not counted.
#include "telemetry.h"
#include "vx.h"

static char *git(const char *const *args)
{
    struct list a = {};
    push(&a, "/usr/bin/env");
    push(&a, "git");
    push(&a, "-c");
    push(&a, "core.quotePath=false");
    while (*args)
        push(&a, *args++);
    return capture(&a);
}

#define GIT(...) git((const char *const[]){__VA_ARGS__, nullptr})

// The next line of *at, or nullptr at the end.
static char *next_line(char **at)
{
    char *line = *at, *end = strchr(line, '\n');
    if (!*line)
        return nullptr;
    if (end)
        *end++ = '\0';
    *at = end ? end : line + strlen(line);
    return line;
}

// The component a file belongs to: "urt" for lib/urt/heap.c.
static const char *component(const char *path)
{
    const char *below = strchr(path, '/');
    if (!below)
        return path;
    below++;
    return fmt("%.*s", (int)strcspn(below, "/"), below);
}

static void count(struct tm_counts *c, struct list names[TM_GROUPS])
{
    // Against the empty tree every line of HEAD is an added one.
    char *empty = GIT("hash-object", "-t", "tree", "/dev/null");
    empty[strcspn(empty, "\n")] = '\0';
    char *at = GIT("diff", "--numstat", "--no-renames", "--no-ext-diff", empty, "HEAD");
    int unknown = 0;
    for (char *line; (line = next_line(&at));) {
        char *path = strrchr(line, '\t');
        if (!path)
            die("unexpected output from git: %s", line);
        path++;
        enum tm_group g = tm_classify(path);
        if (g == TM_NOT_SOURCE)
            continue;
        if (g == TM_UNKNOWN || *path == '"' || *line == '-') {
            fprintf(stderr, "vx: %s: unclassified source file\n", path);
            unknown++;
            continue;
        }
        c->lines[g] += strtoul(line, nullptr, 10);
        c->files[g]++;
        const char *name = component(path);
        size_t i = 0;
        while (i < names[g].n && strcmp(names[g].v[i], name))
            i++;
        if (i == names[g].n)
            push(&names[g], name);
    }
    if (unknown)
        die("give each a rule in tools/vx/telemetry.c");
}

static void uncommitted(void)
{
    char *at = GIT("status", "--porcelain", "--no-renames", "--untracked-files=all");
    size_t n = 0;
    for (char *line; (line = next_line(&at));) {
        if (strlen(line) > 3 && tm_classify(line + 3) != TM_NOT_SOURCE)
            n++;
    }
    if (n)
        fprintf(stderr, "vx: counted HEAD; %zu uncommitted source files are not in these figures\n",
                n);
}

static void print(const struct tm_counts *c, struct list names[TM_GROUPS], const char *commit)
{
    static const char *const titles[TM_GROUPS] = {"kernel",        "drivers",        "userland",
                                                  "boot + shared", "tests + models", "host vx"};
    char number[32];
    printf("delivered LOC at %s\n\n", commit);
    printf("%-16s %9s %6s\n", "", "LOC", "files");
    for (int g = 0; g < TM_GROUPS; g++) {
        printf("%-16s %9s %6zu ", titles[g], tm_number(&number, c->lines[g]), c->files[g]);
        for (size_t i = 0; i < names[g].n; i++)
            printf(" %s", names[g].v[i]);
        printf("\n");
    }
    printf("\n%-16s %9s\n", "delivered", tm_number(&number, tm_delivered(c)));
    printf("%-16s %9s\n", "repo total", tm_number(&number, tm_total(c)));
}

static void write_site(const char *site, const struct tm_counts *c, const char *commit)
{
    const char *path = fmt("%s/index.html", site);
    size_t size;
    char *page = read_file(path, &size);
    if (!page)
        die("%s: cannot read; is the website checked out there?", path);
    if (strlen(page) != size)
        die("%s: has a NUL byte", path);
    char *out;
    const char *error = tm_rewrite(page, c, commit, &out);
    if (error)
        die("%s: %s", path, error);
    bool same = !strcmp(page, out);
    write_file(path, out, strlen(out));
    printf("\nvx: %s %s\n", path, same ? "already up to date" : "updated");
    free(out);
    free(page);
}

int telemetry(int argc, char **argv)
{
    const char *site = nullptr;
    if (argc && !strcmp(argv[0], "--site") && argc <= 2)
        site = argc == 2 ? argv[1] : "../vectra-os.org"; // from the root
    else if (argc)
        die("usage: vx telemetry [--site [PATH]]");

    struct tm_counts c = {};
    struct list names[TM_GROUPS] = {};
    char *commit = GIT("rev-parse", "--short=7", "HEAD");
    commit[strcspn(commit, "\n")] = '\0';
    count(&c, names);
    uncommitted();
    print(&c, names, commit);
    if (site)
        write_site(site, &c, commit);
    return 0;
}
