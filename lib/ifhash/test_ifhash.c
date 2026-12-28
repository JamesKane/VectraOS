// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <rt/test.h>
#include <ifhash/ifhash.h>

static void hash(const char *source, uint8_t out[32])
{
    char scratch[512];
    struct sha256 s;
    sha256_init(&s);
    ifhash_header(&s, "a.h", source, strlen(source), scratch, nullptr, nullptr);
    sha256_final(&s, out);
}

static bool same(const char *a, const char *b)
{
    uint8_t x[32], y[32];
    hash(a, x);
    hash(b, y);
    return !memcmp(x, y, 32);
}

static char included[64];

static void note_include(void *ctx, const char *name, size_t length, bool quoted)
{
    (void)ctx;
    size_t used = strlen(included);
    snprintf(included + used, sizeof included - used, "%c%.*s;", quoted ? 'q' : 'a', (int)length,
             name);
}

int main(void)
{
    // Comments and layout do not count.
    CHECK(same("int f(int a);", "  int\nf( int a /* why */ ) ; // x\n"));
    CHECK(same("#define A 1\n", "#define A /* one */ 1\n"));
    CHECK(same("#define A 1 + \\\n 2\n", "#define A 1 + 2\n"));
    // What changes a meaning does.
    CHECK(!same("struct s { int a; };", "struct s { long long a; };"));
    CHECK(!same("#define A 1\n", "#define A 2\n"));
    CHECK(!same("#define f(x) x\n", "#define f (x) x\n"));
    CHECK(!same("#define S #x\n", "#define S # x\n"));
    CHECK(!same("int x = a+ +b;", "int x = a++b;"));
    CHECK(!same("#define A 1\nint x;", "#define A 1 int x;"));
    CHECK(!same("char *s = \"a b\";", "char *s = \"a  b\";"));
    CHECK(!same("char *s = \"/*\";", "char *s = \"\";"));
    CHECK(same("int n = 1'000;", "int  n = 1'000 ;"));
    CHECK(!same("static inline int f(void) { return 1; }",
                "static inline int f(void) { return 2; }"));

    char scratch[256];
    const char *source = "#include <rt/export.h>\n  # include \"b.h\"\n// #include <no.h>\n";
    struct sha256 s;
    sha256_init(&s);
    ifhash_header(&s, "a.h", source, strlen(source), scratch, note_include, nullptr);
    CHECK(!strcmp(included, "art/export.h;qb.h;"));

    // Unterminated things end at the end.
    CHECK(!same("/* open", "x"));
    CHECK(!same("\"open", "x"));
    CHECK(same("", "/* only */"));
    return TEST_RESULT();
}
