// SPDX-License-Identifier: BSD-2-Clause
#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <remoteset/remoteset.h>
#include <sha256/sha256.h>
#include "keep.h"

#define PATH 1200

static void part(struct sha256 *h, const char *name, const void *data, size_t n)
{
    uint64_t size = n;
    sha256_update(h, name, strlen(name) + 1);
    sha256_update(h, &size, sizeof size);
    sha256_update(h, data, n);
}

bool keep_set_digest(const uint8_t *kernel, size_t kernel_size, const uint8_t *bootfs,
                     size_t bootfs_size, char out[KEEP_HEX])
{
    struct sha256 h;
    sha256_init(&h);
    if (kernel)
        part(&h, "kernel", kernel, kernel_size);
    if (bootfs) {
        struct bootimg_entry e;
        if (!bootimg_entry(bootfs, bootfs_size, 0, &e))
            return false;
        const char *name;
        for (unsigned i = 0; (name = remote_set_member(i)); i++) {
            // A member that is missing is told apart from an empty one.
            if (bootimg_find(bootfs, bootfs_size, name, &e))
                part(&h, name, e.data, e.size);
            else
                part(&h, "missing", name, strlen(name));
        }
    }
    uint8_t hash[32];
    sha256_final(&h, hash);
    for (int i = 0; i < 32; i++)
        snprintf(out + 2 * i, 3, "%02x", hash[i]);
    return true;
}

static void parents(const char *path)
{
    char p[PATH];
    snprintf(p, sizeof p, "%s", path);
    for (char *s = p + 1; (s = strchr(s, '/')); s++) {
        *s = '\0';
        (void)mkdir(p, 0777);
        *s = '/';
    }
}

// The first line of a file, without its newline.
static bool line_of(const char *path, char *out, size_t cap)
{
    FILE *f = fopen(path, "r");
    if (!f)
        return false;
    bool ok = fgets(out, (int)cap, f) != nullptr;
    fclose(f);
    if (ok)
        out[strcspn(out, "\n")] = '\0';
    return ok;
}

// Through a temporary name, so that a cut leaves the old or the new.
static bool put(const char *path, const void *data, size_t n, mode_t mode)
{
    char tmp[PATH];
    parents(path);
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f)
        return false;
    bool ok = fwrite(data, 1, n, f) == n;
    ok &= !fclose(f);
    return ok && !chmod(tmp, mode) && !rename(tmp, path);
}

static bool copy(const char *from, const char *to)
{
    FILE *f = fopen(from, "rb");
    if (!f)
        return false;
    size_t cap = 1 << 20, n = 0;
    char *data = malloc(cap);
    while (data && (n += fread(data + n, 1, cap - n, f)) == cap) {
        char *more = realloc(data, cap *= 2);
        if (!more)
            free(data);
        data = more;
    }
    bool ok = data && !ferror(f);
    fclose(f);
    ok = ok && put(to, data, n, 0755);
    free(data);
    return ok;
}

bool keep_faults_needed(const char *faults_dir, const char *node_dir, const char *set)
{
    char path[PATH], have[KEEP_HEX];
    snprintf(path, sizeof path, "%s/%s", faults_dir, set);
    if (!access(path, F_OK))
        return false;
    if (!node_dir)
        return true;
    snprintf(path, sizeof path, "%s/committed.set", node_dir);
    return !line_of(path, have, sizeof have) || strcmp(have, set) != 0;
}

bool keep_faults_passed(const char *faults_dir, const char *set)
{
    char path[PATH];
    snprintf(path, sizeof path, "%s/%s", faults_dir, set);
    return put(path, "passed\n", 7, 0644);
}

static bool stamp_ok(const char *stamp)
{
    return strlen(stamp) == KEEP_STAMP && strspn(stamp, "0123456789abcdef") == KEEP_STAMP;
}

bool keep_staged(const char *node_dir, const char *stamp, const char *client, const char *set)
{
    if (!stamp_ok(stamp))
        return false;
    char path[PATH];
    snprintf(path, sizeof path, "%s/staged-%s", node_dir, stamp);
    if (!copy(client, path))
        return false;
    snprintf(path, sizeof path, "%s/staged-%s.set", node_dir, stamp);
    return put(path, set, strlen(set), 0644);
}

bool keep_committed(const char *node_dir, const char *stamp)
{
    if (!stamp_ok(stamp))
        return false;
    char from[PATH], to[PATH];
    snprintf(from, sizeof from, "%s/staged-%s", node_dir, stamp);
    if (access(from, F_OK))
        return false;
    // The set first: a cut between the two leaves the older client, which the
    // newer base then still answers or the next commit replaces.
    snprintf(from, sizeof from, "%s/staged-%s.set", node_dir, stamp);
    snprintf(to, sizeof to, "%s/committed.set", node_dir);
    if (rename(from, to))
        return false;
    snprintf(from, sizeof from, "%s/staged-%s", node_dir, stamp);
    snprintf(to, sizeof to, "%s/committed", node_dir);
    if (rename(from, to))
        return false;
    // Whatever else was staged has been overtaken.
    DIR *d = opendir(node_dir);
    for (struct dirent *e; d && (e = readdir(d));) {
        if (!strncmp(e->d_name, "staged-", 7)) {
            snprintf(from, sizeof from, "%s/%s", node_dir, e->d_name);
            (void)unlink(from);
        }
    }
    if (d)
        closedir(d);
    return true;
}

bool keep_client(const char *node_dir, char *out, size_t cap)
{
    snprintf(out, cap, "%s/committed", node_dir);
    return !access(out, X_OK);
}

// A field of the record holds no separator.
static void field(FILE *f, const char *text, char after)
{
    for (; *text; text++)
        fputc(*text == '\t' || *text == '\n' ? ' ' : *text, f);
    fputc(after, f);
}

bool keep_record(const char *path, const char *date, const char *commit, const char *node,
                 const char *kind, const char *what, const char *result, double seconds)
{
    parents(path);
    FILE *f = fopen(path, "a");
    if (!f)
        return false;
    field(f, date, '\t');
    field(f, commit, '\t');
    field(f, node, '\t');
    field(f, kind, '\t');
    field(f, what, '\t');
    field(f, result, '\t');
    fprintf(f, "%.1f\n", seconds);
    return !fclose(f);
}

unsigned keep_record_count(const char *path, const char *commit, const char *kind,
                           const char *result)
{
    FILE *f = fopen(path, "r");
    if (!f)
        return 0;
    unsigned count = 0;
    static char line[8192];
    while (fgets(line, sizeof line, f)) {
        const char *at[7] = {};
        size_t n[7] = {};
        char *p = line;
        for (unsigned i = 0; i < 7 && p; i++) {
            at[i] = p;
            n[i] = strcspn(p, "\t\n");
            p = p[n[i]] == '\t' ? p + n[i] + 1 : nullptr;
        }
        if (!at[6])
            continue;
        const struct {
            const char *want;
            unsigned field;
        } match[] = {{commit, 1}, {kind, 3}, {result, 5}};
        bool all = true;
        for (unsigned i = 0; i < 3; i++)
            all &=
                !match[i].want || (strlen(match[i].want) == n[match[i].field] &&
                                   !memcmp(match[i].want, at[match[i].field], n[match[i].field]));
        count += all;
    }
    fclose(f);
    return count;
}
