// SPDX-License-Identifier: BSD-2-Clause
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <remoteset/remoteset.h>
#include <rt/test.h>
#include "keep.h"

static char dir[] = "/tmp/vx-keep-XXXXXX";

static const char *in(const char *name)
{
    static char path[8][256];
    static unsigned next;
    char *p = path[next++ % 8];
    snprintf(p, 256, "%s/%s", dir, name);
    return p;
}

static void write_text(const char *path, const char *text)
{
    FILE *f = fopen(path, "w");
    if (f) {
        fputs(text, f);
        fclose(f);
    }
}

static bool reads(const char *path, const char *text)
{
    char got[256] = {};
    FILE *f = fopen(path, "r");
    if (!f)
        return false;
    size_t n = fread(got, 1, sizeof got - 1, f);
    fclose(f);
    return n == strlen(text) && !memcmp(got, text, n);
}

// A boot image of the set's first two members and one file outside it.
static size_t image(uint8_t *out, size_t cap, const char *member, const char *other)
{
    const struct bootimg_file f[] = {
        {remote_set_member(0), member, strlen(member)},
        {remote_set_member(1), "launcher", 8},
        {"bin/shell", other, strlen(other)},
    };
    return bootimg_write(out, cap, f, 3);
}

// R11: the digest follows the kernel and the set, and nothing else.
static void sets(void)
{
    static uint8_t a[65536], b[65536], c[65536];
    size_t na = image(a, sizeof a, "one", "x"), nb = image(b, sizeof b, "one", "yy"),
           nc = image(c, sizeof c, "two", "x");
    CHECK(na && nb && nc);
    const uint8_t *k = (const uint8_t *)"kernel", *k2 = (const uint8_t *)"kernal";
    char first[KEEP_HEX], got[KEEP_HEX];
    CHECK(keep_set_digest(k, 6, a, na, first));
    CHECK(keep_set_digest(k, 6, b, nb, got) && !strcmp(got, first));
    CHECK(keep_set_digest(k, 6, c, nc, got) && strcmp(got, first));
    CHECK(keep_set_digest(k2, 6, a, na, got) && strcmp(got, first));
    CHECK(!keep_set_digest(nullptr, 0, k, 6, got));

    // Owed until passed, and never for the committed base's own set.
    const char *faults = in("faults"), *node = in("node");
    CHECK(keep_faults_needed(faults, node, first));
    CHECK(keep_faults_passed(faults, first));
    CHECK(!keep_faults_needed(faults, node, first));
}

// R12: a base's client is kept until a newer base is committed.
static void bases(void)
{
    const char *node = in("node"), *client = in("client");
    char path[256];
    CHECK(!keep_client(node, path, sizeof path));
    write_text(client, "client 1");
    CHECK(keep_staged(node, "1111111111111111", client, "set1"));
    CHECK(!keep_client(node, path, sizeof path)); // staged is not committed
    CHECK(!keep_committed(node, "2222222222222222"));
    CHECK(keep_committed(node, "1111111111111111"));
    CHECK(keep_client(node, path, sizeof path) && reads(path, "client 1"));
    CHECK(!keep_faults_needed(in("none"), node, "set1"));
    CHECK(keep_faults_needed(in("none"), node, "set2"));

    // A newer one staged, and another that never commits: the first stays until
    // the newer is committed.
    write_text(client, "client 2");
    CHECK(keep_staged(node, "2222222222222222", client, "set2"));
    CHECK(keep_staged(node, "3333333333333333", client, "set3"));
    CHECK(reads(path, "client 1"));
    CHECK(keep_committed(node, "2222222222222222"));
    CHECK(reads(path, "client 2"));
    CHECK(!keep_committed(node, "3333333333333333"));
    CHECK(!keep_staged(node, "../x", client, "set"));
}

static void records(void)
{
    const char *path = in("hardware/runs.tsv");
    CHECK(keep_record_count(path, nullptr, nullptr, nullptr) == 0);
    CHECK(keep_record(path, "d", "abc", "board", "step", "status", "ok", 1.25));
    CHECK(keep_record(path, "d", "abc", "board", "step", "a\tb\nc", "failed", 0));
    CHECK(keep_record(path, "d", "abc", "board", "host-os-boot", "first deploy", "-", 0));
    CHECK(keep_record(path, "d", "def", "board", "host-os-boot", "again", "-", 0));
    CHECK(keep_record_count(path, nullptr, nullptr, nullptr) == 4);
    CHECK(keep_record_count(path, "abc", "step", nullptr) == 2);
    CHECK(keep_record_count(path, "abc", "step", "ok") == 1);
    CHECK(keep_record_count(path, "abc", "host-os-boot", nullptr) == 1);
    CHECK(keep_record_count(path, nullptr, "host-os-boot", nullptr) == 2);
}

int main(void)
{
    if (!mkdtemp(dir))
        return 1;
    sets();
    bases();
    records();
    char command[128];
    snprintf(command, sizeof command, "rm -rf %s", dir);
    if (system(command))
        return 1;
    return TEST_RESULT();
}
