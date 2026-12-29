// SPDX-License-Identifier: BSD-2-Clause
#include <string.h>
#include <rt/test.h>
#include <modfile/modfile.h>

static struct mod m;
static char text[512];

static const char *parse(const char *source, unsigned *line)
{
    snprintf(text, sizeof text, "%s", source);
    return mod_parse(&m, text, line);
}

#define REFUSED(source, at, what)                                                                  \
    do {                                                                                           \
        unsigned where;                                                                            \
        const char *error = parse(source, &where);                                                 \
        CHECK(error && !strcmp(error, what) && where == (at));                                     \
    } while (0)

int main(void)
{
    unsigned line;
    CHECK(!parse("# c\nname rt\nkind lib\nsrc a.c b.c # two\nsrc.arm64 arm64/e.S\ndeps elf\n"
                 "test t.c\n",
                 &line));
    CHECK(!strcmp(m.name, "rt") && m.kind == MOD_LIB && m.source_count == 3);
    CHECK(m.sources[2].arches == ARCH_ARM64 && !strcmp(m.sources[2].path, "arm64/e.S"));
    CHECK(m.envs == (ENV_KERNEL | ENV_USER | ENV_EFI) && m.arches == (ARCH_ARM64 | ARCH_AMD64));
    CHECK(m.dep_count == 1 && m.test_count == 1);
    CHECK(!parse("name p\nkind static\n", &line) && m.envs == ENV_KERNEL);

    CHECK(!parse("name s\nkind shlib\nsrc a.c\nstart s.c\ndeps api\nprovides api\nrequires api\n",
                 &line));
    CHECK(m.start_count == 1 && m.provides_count == 1 && m.requires_count == 1);
    REFUSED("name a\nkind lib\nstart s.c\n", 0, "start is for a shlib");
    REFUSED("name a\nkind static\nprovides x\n", 0,
            "provides and requires are for programs and shlibs");
    CHECK(!parse("name a\nkind lib\ninterface a.idl b.idl\n", &line) && m.interface_count == 2);
    REFUSED("name a\ninterface a.h\n", 2, "an interface file ends in .idl");
    REFUSED("name a\ninterface d/a.idl\n", 2, "path leaves the module");

    REFUSED("name a\nflags -O0\n", 2, "unknown directive");
    REFUSED("name a\nname b\n", 2, "repeated directive");
    REFUSED("name a\nkind tool\n", 2, "unknown kind");
    REFUSED("name a/b\n", 1, "bad name");
    REFUSED("name a\nsrc ../x.c\n", 2, "path leaves the module");
    REFUSED("name a\nsrc.rv64 x.c\n", 2, "unknown arch");
    REFUSED("name a\ndeps\n", 2, "directive needs a value");
    CHECK(!parse("name a\n", &line) && m.kind == MOD_PROGRAM && m.envs == ENV_USER);
    REFUSED("kind lib\n", 0, "no name");
    REFUSED("name a\nkind efi\ntargets user\n", 0, "target does not fit the kind");
    return TEST_RESULT();
}
