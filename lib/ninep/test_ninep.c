// SPDX-License-Identifier: BSD-2-Clause
#include <rt/test.h>
#include <string.h>
#include <ninep/ninep.h>

static uint64_t seed = UINT64_C(0x9e3779b97f4a7c15);

static uint64_t next(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

static struct ninep_str str(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

// One message of every type, with fields that are not zero.
static bool sample(uint8_t type, struct ninep_msg *m)
{
    static const uint8_t data[] = "some bytes";
    *m = (struct ninep_msg){
        .type = type,
        .tag = 7,
        .oldtag = 6,
        .fid = 1,
        .afid = NINEP_NOFID,
        .newfid = 2,
        .msize = 8192,
        .iounit = 100,
        .perm = 0664,
        .count = sizeof data,
        .offset = UINT64_C(0x0102030405060708),
        .mode = 1,
        .version = str(NINEP_VERSION),
        .uname = str("host"),
        .aname = str(""),
        .name = str("n\xc3\xa9"),
        .ename = str("file does not exist"),
        .nwname = 2,
        .nwqid = 2,
        .wname = {str("a"), str("bc")},
        .wqid = {{NINEP_QTDIR, 1, 2}, {0, 3, 4}},
        .qid = {NINEP_QTDIR, 5, UINT64_C(1) << 60},
        .stat = {.qid = {0, 1, 9},
                 .mode = 0664,
                 .atime = 1,
                 .mtime = 2,
                 .length = 3,
                 .name = str("f"),
                 .uid = str("none"),
                 .gid = str("none"),
                 .muid = str("")},
        .data = data,
    };
    return type >= NINEP_TVERSION && type <= NINEP_RWSTAT && type != 106;
}

static uint8_t one[4096], two[4096];

static void test_round_trip(void)
{
    unsigned types = 0;
    for (unsigned t = 0; t < 256; t++) {
        struct ninep_msg m, got;
        if (!sample((uint8_t)t, &m)) {
            m.type = (uint8_t)t;
            CHECK(!ninep_encode(&m, one, sizeof one));
            continue;
        }
        types++;
        size_t n = ninep_encode(&m, one, sizeof one);
        CHECK(n >= NINEP_HEADER);
        CHECK(ninep_frame(one, n, 8192) == (int64_t)n);
        CHECK(ninep_frame(one, n - 1, 8192) == 0);
        CHECK(ninep_decode(one, n, &got) == NINEP_OK);
        // What was decoded says the same again.
        CHECK(ninep_encode(&got, two, sizeof two) == n && !memcmp(one, two, n));
        // Every length short of it does not fit, and writes nothing past it.
        for (size_t k = 0; k < n; k++) {
            two[k] = 0x5a;
            CHECK(!ninep_encode(&m, two, k));
            CHECK(two[k] == 0x5a);
        }
    }
    CHECK(types == 27);
}

static void test_damage(void)
{
    for (unsigned t = NINEP_TVERSION; t <= NINEP_RWSTAT; t++) {
        struct ninep_msg m, got;
        if (!sample((uint8_t)t, &m))
            continue;
        size_t n = ninep_encode(&m, one, sizeof one);
        // Cut anywhere, with its size made to agree or not: refused.
        for (size_t k = 0; k < n; k++) {
            CHECK(ninep_decode(one, k, &got) == NINEP_BAD);
            if (k < 4)
                continue;
            memcpy(two, one, k);
            two[0] = (uint8_t)k;
            two[1] = (uint8_t)(k >> 8);
            two[2] = two[3] = 0;
            CHECK(ninep_decode(two, k, &got) == NINEP_BAD);
        }
        // A byte more, counted in its size: refused.
        memcpy(two, one, n);
        two[n] = 0;
        two[0] = (uint8_t)(n + 1);
        CHECK(ninep_decode(two, n + 1, &got) == NINEP_BAD);
        // Each byte flipped: whatever comes of it stays in the buffer.
        for (size_t i = 0; i < n; i++) {
            for (unsigned bit = 0; bit < 8; bit++) {
                uint8_t *exact = __builtin_malloc(n);
                memcpy(exact, one, n);
                exact[i] ^= (uint8_t)(1u << bit);
                (void)ninep_decode(exact, n, &got);
                __builtin_free(exact);
            }
        }
    }
}

static void test_random(void)
{
    for (unsigned round = 0; round < 200000; round++) {
        size_t n = next() % 96;
        uint8_t *exact = __builtin_malloc(n ? n : 1);
        for (size_t i = 0; i < n; i++)
            exact[i] = (uint8_t)(next() % (round & 1 ? 4 : 256));
        if (n >= 5) {
            exact[0] = (uint8_t)n;
            exact[1] = exact[2] = exact[3] = 0;
            exact[4] = (uint8_t)(100 + next() % 32);
        }
        struct ninep_msg m;
        struct ninep_stat s;
        if (ninep_decode(exact, n, &m) == NINEP_OK) {
            size_t k = ninep_encode(&m, two, sizeof two);
            if (k != n)
                fprintf(stderr, "type %u n %zu k %zu\n", m.type, n, k);
            CHECK(k == n);
        }
        CHECK(ninep_stat_decode(exact, n, &s) <= n);
        (void)ninep_frame(exact, n, 8192);
        __builtin_free(exact);
    }
}

static bool name_ok(const char *bytes, size_t n)
{
    struct ninep_msg m = {.type = NINEP_RERROR, .ename = {bytes, (uint16_t)n}}, got;
    size_t k = ninep_encode(&m, one, sizeof one);
    return ninep_decode(one, k, &got) == NINEP_OK;
}

static void test_refusals(void)
{
    CHECK(name_ok("\xf4\x8f\xbf\xbf", 4));  // the last scalar
    CHECK(!name_ok("a\0b", 3));             // NUL
    CHECK(!name_ok("\xc0\xaf", 2));         // overlong
    CHECK(!name_ok("\xed\xa0\x80", 3));     // a surrogate
    CHECK(!name_ok("\xf4\x90\x80\x80", 4)); // past the last
    CHECK(!name_ok("\xc3", 1));             // cut short
    CHECK(!name_ok("\x80", 1));

    struct ninep_msg m = {.type = NINEP_TWALK, .nwname = NINEP_WALK_MAX}, got;
    for (unsigned i = 0; i < NINEP_WALK_MAX; i++)
        m.wname[i] = str("x");
    size_t n = ninep_encode(&m, one, sizeof one);
    CHECK(ninep_decode(one, n, &got) == NINEP_OK && got.nwname == NINEP_WALK_MAX);
    one[15] = NINEP_WALK_MAX + 1; // nwname, after size, type, tag, fid, newfid
    CHECK(ninep_decode(one, n, &got) == NINEP_BAD);

    // An extension's type: framed, and not known.
    static const uint8_t rename[] = {7, 0, 0, 0, 128, 3, 0};
    CHECK(ninep_decode(rename, sizeof rename, &got) == NINEP_UNKNOWN && got.tag == 3);
    static const uint8_t small[] = {6, 0, 0, 0, 100, 0}, large[] = {1, 32, 0, 0};
    CHECK(ninep_frame(small, sizeof small, 8192) == -1);
    CHECK(ninep_frame(large, sizeof large, 8192) == -1);
}

int main(void)
{
    test_round_trip();
    test_damage();
    test_random();
    test_refusals();
    return TEST_RESULT();
}
