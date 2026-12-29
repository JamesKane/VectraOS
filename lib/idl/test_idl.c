// SPDX-License-Identifier: BSD-2-Clause
// The generator: what it refuses, ordinals and fingerprints. What it writes is
// compiled and run by tests/m3/wire.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <rt/test.h>
#include <idl/idl.h>

static char error[256];
static struct idl_output out;

static const char *files;

static char *import(void *ctx, const char *name, size_t *length)
{
    (void)ctx;
    if (strcmp(name, "m/base") || !files)
        return nullptr;
    char *copy = strdup(files);
    *length = strlen(copy);
    return copy;
}

static bool generate_with(const char *source, uint64_t (*ordinal)(const char *))
{
    free(out.header);
    free(out.manual);
    struct idl_options options = {.import = import, .ordinal = ordinal};
    return idl_generate(&options, "t.idl", source, strlen(source), &out, error);
}

static bool generate(const char *source)
{
    return generate_with(source, nullptr);
}

static void refused(int line, const char *source, const char *what)
{
    bool ok = !generate(source) && strstr(error, what) && !out.header;
    if (!ok) {
        fprintf(stderr, "line %d: wanted \"%s\", got \"%s\"\n", line, what, error);
        CHECK(ok);
    }
}

#define REFUSED(source, what) refused(__LINE__, "library t;\n" source, what)

static void test_refusals(void)
{
    REFUSED("struct A { a: A; }", "t.idl:2: unknown type A");
    REFUSED("struct A { a: vector<B>; }", "unknown type B");
    REFUSED("struct A {}", "is empty");
    REFUSED("struct A { a: u8; a: u8; }", "a is there twice");
    REFUSED("struct A { a: u8; } struct A { a: u8; }", "A is there twice");
    REFUSED("struct A { int: u8; }", "int is a C keyword");
    REFUSED("struct A { a: u8?\?; }", "expected ;");
    REFUSED("struct A { a: u8 }", "expected ;");
    REFUSED("struct TEvent { a: u8; } struct t_event { a: u8; }", "would be declared twice");
    REFUSED("enum E { }", "no values");
    REFUSED("enum E { a = 1, b = 1 }", "repeats a value");
    REFUSED("enum E : u8 { a = 256 }", "does not fit");
    REFUSED("enum E : string { a }", "cannot be the base");
    REFUSED("bits B { a }", "needs its value");
    REFUSED("union U { body; }", "cannot be called body");
    REFUSED("union U { a: u32; }", "a case is a struct");
    REFUSED("union U { a(h: handle); }", "no handles in unions");
    REFUSED("struct S { h: handle; } union U { a: S; }", "no handles in unions");
    REFUSED("struct S { h: vector<handle>; }", "no handles in vectors");
    REFUSED("struct S { h: handle; } struct T { v: vector<S?>; }", "no handles in vectors");
    REFUSED("protocol P { event e(h: handle); }", "no handles in events");
    REFUSED("protocol P { call c(a: handle, b: handle, c: handle, d: handle?); }",
            "more than 3 handles");
    REFUSED("struct S { a: handle; b: handle; }\n"
            "protocol P { call c() -> (x: S, y: S?); }",
            "more than 3 handles");
    REFUSED("protocol P { call c(); oneway c(); }", "two methods called c");
    REFUSED("protocol P { compose Q; }", "unknown protocol Q");
    REFUSED("protocol P { call c() error E; }", "is not an i32 enum");
    REFUSED("enum E : u32 { a } protocol P { call c() error E; }", "is not an i32 enum");
    REFUSED("enum E : i32 { a = -1 } protocol P { call c() error E; }", "positive");
    REFUSED("protocol P { oneway c() -> (a: u8); }", "expected ;");
    REFUSED("protocol P { call dispatch(); }", "would be declared twice");
    REFUSED("protocol P { call c(); call c_start(); }", "would be declared twice");
    REFUSED("import m/nothing;", "cannot import m/nothing");
    REFUSED("const N = 3000000000;", "at most");
    REFUSED("nonsense", "expected a declaration");
    REFUSED("#define A 1\n", "expected a declaration");
    refused(__LINE__, "struct A { a: u8; }", "expected library");
    refused(__LINE__, "", "expected library");

    // Deeper than the decoder is to go.
    char source[4096] = "library t;\nstruct S0 { a: u8; }\n";
    for (int i = 1; i < 20; i++)
        snprintf(source + strlen(source), sizeof source - strlen(source),
                 "struct S%d { a: S%d; }\n", i, i - 1);
    refused(__LINE__, source, "nested too deeply");
}

static uint64_t same_for_all(const char *name)
{
    (void)name;
    return 7;
}

static void test_ordinals(void)
{
    // FNV-1a 64's own vectors, with bit 63 cleared.
    CHECK(idl_ordinal("") == (0xcbf29ce484222325u & ~(UINT64_C(1) << 63)));
    CHECK(idl_ordinal("a") == (0xaf63dc4c8601ec8cu & ~(UINT64_C(1) << 63)));
    CHECK(!generate_with("library t; protocol P { call a(); call b(); }", same_for_all));
    CHECK(strstr(error, "t.P.a and t.P.b have one ordinal"));
    CHECK(!generate_with("library t; protocol P { call a(); event b(); }", same_for_all));
}

// The bytes of the fingerprint as written in the header.
static void hash_of(const char *source, char *into, size_t size)
{
    CHECK(generate(source));
    const char *at = out.header ? strstr(out.header, "_schema_hash[32] = {") : nullptr;
    CHECK(at);
    if (at)
        snprintf(into, size, "%.*s", (int)strcspn(at, "}"), at);
}

#define BASE "library t; struct S { a: u32; } "

static void test_fingerprint(void)
{
    char one[512], two[512];
    hash_of(BASE "protocol P { call a(s: S); call b(); }", one, sizeof one);
    // Order, comments and layout do not count.
    hash_of(BASE "// c\nprotocol P {\n call b();\n call a(s: S);\n}", two, sizeof two);
    CHECK(!strcmp(one, two));
    static const char *const others[] = {
        "library t; struct S { a: i32; } protocol P { call a(s: S); call b(); }",
        "library t; struct S { z: u32; } protocol P { call a(s: S); call b(); }",
        BASE "protocol P { call a(s: S?); call b(); }",
        BASE "protocol P { call a(s: S); oneway b(); }",
        BASE "protocol P { call a(s: S) -> (n: u8); call b(); }",
        BASE "protocol P { call a(s: S); }",
        BASE "enum E : i32 { x } protocol P { call a(s: S) error E; call b(); }",
    };
    for (size_t i = 0; i < sizeof others / sizeof *others; i++) {
        hash_of(others[i], two, sizeof two);
        CHECK(strcmp(one, two));
    }
}

static void test_output(void)
{
    files = "library base; struct Q { n: u32; }\n"
            "protocol Base { call ping(q: Q) -> (q: Q); event moved(n: u32); }";
    CHECK(generate("library my.lib;\n"
                   "import m/base;\n"
                   "// What it is.\n"
                   "protocol FileServer {\n"
                   "    compose Base;\n"
                   "    compose Base;\n"
                   "    // Doc.\n"
                   "    call take(v: vector<vector<Q>>, w: u32?);\n"
                   "}\n"));
    CHECK(!strcmp(out.library, "my_lib"));
    CHECK(strstr(out.header, "#include <m/base.h>"));
    // The composed method keeps its ordinal and types, under the new prefix.
    char ordinal[32];
    snprintf(ordinal, sizeof ordinal, "0x%016llx",
             (unsigned long long)idl_ordinal("base.Base.ping"));
    CHECK(strstr(out.header, ordinal));
    CHECK(strstr(out.header, "static inline int32_t my_lib_file_server_ping("));
    CHECK(strstr(out.header, "const struct base_ping_request *request"));
    CHECK(strstr(out.header, "// Doc.\n"));
    CHECK(!strstr(out.header, "struct base_q {"));
    CHECK(strstr(out.manual, "page my_lib 6\n") && strstr(out.manual, "# Protocol FileServer"));
    CHECK(strstr(out.manual, "call take(v: vector<vector<Q>>, w: u32?)"));
    // The same method from two libraries is two methods of one name.
    REFUSED("import m/base; protocol P { compose Base; call ping(); }", "two methods called ping");
    files = "library base; nonsense";
    REFUSED("import m/base;", "m/base.idl:1: expected a declaration");
    files = nullptr;
}

int main(void)
{
    test_refusals();
    test_ordinals();
    test_fingerprint();
    test_output();
    free(out.header);
    free(out.manual);
    return TEST_RESULT();
}
