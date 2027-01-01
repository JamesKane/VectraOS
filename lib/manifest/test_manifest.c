// SPDX-License-Identifier: BSD-2-Clause
#include <stdio.h>
#include <string.h>
#include <rt/test.h>
#include <manifest/manifest.h>

static struct manifest_error error;

static bool parse(struct manifest *m, const char *text)
{
    static char scratch[16][2048];
    static unsigned next;
    error = (struct manifest_error){};
    return manifest_parse(m, "t.manifest", text, strlen(text), scratch[next++ % 16], &error);
}

static bool refused(const char *text, unsigned line, const char *what)
{
    static struct manifest m;
    if (parse(&m, text)) {
        fprintf(stderr, "accepted: %s\n", text);
        return false;
    }
    if (error.line == line && !strcmp(error.message, what) && !strcmp(error.file, "t.manifest"))
        return true;
    fprintf(stderr, "got %u: %s\n", error.line, error.message);
    return false;
}

#define HEAD "service a\nprogram a\n"

static void test_every_directive(void)
{
    static struct manifest m;
    CHECK(parse(&m, "# the plumber\n"
                    "service plumber\n"
                    "program bin/plumber\n"
                    "arg -v 'two words'\narg x\n"
                    "env PATH='/bin /x'\nenv E=\n"
                    "describe Passes messages between programs\n"
                    "group desktop\nicon plumber.icon\n"
                    "export per-client\nsrv\nloads\npush\n"
                    "use env\nuse factotum as keys optional\nuse net optional\n"
                    "mount /bin bootfs/bin\nmount / a after create optional\n"
                    "mount /lib/x a/b/c before\n"
                    "grant keys proto=noise-ik 'a b'\n"
                    "restart on-failure\nearly\n"
                    "shutdown ctl sync now\napp The Plumber\npreferences\n"
                    "stack 16\npriority 40\n"
                    "resource programs\nresource mmio\n"));
    CHECK(!strcmp(m.service, "plumber") && !strcmp(m.program, "bin/plumber"));
    CHECK(m.arg_count == 3 && !strcmp(m.args[1], "two words") && !strcmp(m.args[2], "x"));
    CHECK(m.env_count == 2 && !strcmp(m.env[0], "PATH=/bin /x") && !strcmp(m.env[1], "E="));
    CHECK(!strcmp(m.describe, "Passes messages between programs"));
    CHECK(!strcmp(m.group, "desktop") && !strcmp(m.icon, "plumber.icon"));
    CHECK(m.exports && m.per_client && m.srv && m.loads && m.push && m.early && !m.until);
    CHECK(m.wire_count == 6);
    CHECK(!strcmp(m.wires[1].service, "factotum") && !strcmp(m.wires[1].name, "keys") &&
          m.wires[1].flags == MANIFEST_OPTIONAL && !m.wires[1].path);
    CHECK(!strcmp(m.wires[3].path, "/bin") && !strcmp(m.wires[3].service, "bootfs") &&
          !strcmp(m.wires[3].sub, "bin"));
    CHECK(m.wires[4].flags == (MANIFEST_AFTER | MANIFEST_CREATE | MANIFEST_OPTIONAL) &&
          !*m.wires[4].sub);
    CHECK(!strcmp(m.wires[5].sub, "b/c") && m.wires[5].flags == MANIFEST_BEFORE);
    CHECK(m.grant_count == 1 && m.grants[0].count == 2 && !strcmp(m.words[1], "a b"));
    CHECK(m.restart == MANIFEST_RESTART_ON_FAILURE && m.stack == 16 && m.priority == 40);
    CHECK(!strcmp(m.shutdown_file, "ctl") && !strcmp(m.shutdown_text, "sync now"));
    CHECK(!strcmp(m.app, "The Plumber") && m.preferences && !m.test);
    CHECK(manifest_has(&m, MANIFEST_RES_MMIO) && manifest_has(&m, MANIFEST_RES_PROGRAMS) &&
          !manifest_has(&m, MANIFEST_RES_MSI));

    CHECK(parse(&m, HEAD));
    CHECK(m.stack == MANIFEST_STACK_MIN && m.priority == -1 && !m.exports &&
          m.restart == MANIFEST_RESTART_NEVER && !m.describe);
    CHECK(parse(&m, HEAD "until\napp T\n") == false);
    CHECK(parse(&m, HEAD "until\n") && m.until);
    CHECK(parse(&m, HEAD "app T\ntest\n") && m.test);
    for (unsigned r = 0; r < MANIFEST_RES_COUNT; r++) {
        char text[64];
        snprintf(text, sizeof text, HEAD "resource %s\n",
                 manifest_resource_name((enum manifest_resource)r));
        CHECK(parse(&m, text) && m.resources == 1u << r);
    }
}

static void test_parse_errors(void)
{
    CHECK(refused("", 1, "no 'service'"));
    CHECK(refused("# c\nprogram a\n", 2, "'service' must come first"));
    CHECK(refused("service a\n", 1, "no 'program'"));
    CHECK(refused(HEAD "hot\n", 3, "unknown directive 'hot'"));
    CHECK(refused(HEAD "arg 'x\n", 3, "a quote is left open"));
    CHECK(refused(HEAD "service b\n", 3, "a second 'service'"));
    CHECK(refused(HEAD "program b\n", 3, "a second 'program'"));
    CHECK(refused("service a b\n", 1, "'service' takes 1 argument"));
    CHECK(refused("service a/b\n", 1, "bad service name 'a/b'"));
    CHECK(refused("service a\nprogram ../x\n", 2, "bad program '../x'"));
    CHECK(refused("service a\nprogram /x\n", 2, "bad program '/x'"));
    CHECK(refused(HEAD "arg\n", 3, "'arg' takes at least 1 argument"));
    CHECK(refused(HEAD "env X\n", 3, "'env' needs NAME=value"));
    CHECK(refused(HEAD "env =v\n", 3, "'env' needs NAME=value"));
    CHECK(refused(HEAD "env X=1\nenv X=2\n", 4, "a second 'env' of that name"));
    CHECK(refused(HEAD "describe a\ndescribe b\n", 4, "a second 'describe'"));
    CHECK(refused(HEAD "group games\n", 3, "bad group 'games': desktop or system"));
    CHECK(refused(HEAD "icon .x\n", 3, "bad icon file '.x'"));
    CHECK(refused(HEAD "export shared\n", 3, "'export' takes nothing or 'per-client'"));
    CHECK(refused(HEAD "export\nexport\n", 4, "a second 'export'"));
    CHECK(refused(HEAD "srv x\n", 3, "'srv' takes no argument"));
    CHECK(refused(HEAD "loads\nloads\n", 4, "a second 'loads'"));
    CHECK(refused(HEAD "use x y\n", 3, "'use' takes a service, 'as NAME' and 'optional'"));
    CHECK(refused(HEAD "use x/y\n", 3, "bad service name 'x/y'"));
    CHECK(refused(HEAD "use x as machine\n", 3, "bad name 'machine'"));
    CHECK(refused(HEAD "use x\nuse y as x\n", 4, "a second /svc/x"));
    CHECK(refused(HEAD "mount x y\n", 3, "bad path 'x'"));
    CHECK(refused(HEAD "mount /a/../b y\n", 3, "bad path '/a/../b'"));
    CHECK(refused(HEAD "mount /a/ y\n", 3, "bad path '/a/'"));
    CHECK(refused(HEAD "mount /a y//z\n", 3, "bad service path 'y//z'"));
    CHECK(refused(HEAD "mount /a y over\n", 3, "unknown mount option 'over'"));
    CHECK(refused(HEAD "mount /a y create create\n", 3, "'create' twice"));
    CHECK(refused(HEAD "mount /a y before after\n", 3, "both 'before' and 'after'"));
    CHECK(refused(HEAD "grant x\n", 3, "'grant' takes at least 2 arguments"));
    CHECK(refused(HEAD "restart sometimes\n", 3, "'restart' takes never, on-failure or always"));
    CHECK(refused(HEAD "restart never\nrestart always\n", 4, "a second 'restart'"));
    CHECK(refused(HEAD "early x\n", 3, "'early' takes no argument"));
    CHECK(refused(HEAD "until\nrestart always\n", 3, "'until' can't go with 'restart'"));
    CHECK(refused(HEAD "app A\nuntil\n", 4, "'until' can't go with 'app'"));
    CHECK(refused(HEAD "shutdown ctl\n", 3, "'shutdown' takes at least 2 arguments"));
    CHECK(refused(HEAD "export\nshutdown /ctl x\n", 4, "bad file '/ctl'"));
    CHECK(refused(HEAD "shutdown ctl x\n", 3, "'shutdown' needs 'export'"));
    CHECK(refused(HEAD "app\n", 3, "'app' takes at least 1 argument"));
    CHECK(refused(HEAD "preferences\n", 1, "'preferences' needs 'app'"));
    CHECK(refused(HEAD "test\n", 1, "'test' needs 'app'"));
    CHECK(refused(HEAD "app A\ntest\npreferences\n", 3, "'test' and 'preferences' are two kinds"));
    CHECK(refused(HEAD "stack 3\n", 3, "'stack' is 4 to 1024 pages"));
    CHECK(refused(HEAD "stack 1025\n", 3, "'stack' is 4 to 1024 pages"));
    CHECK(refused(HEAD "stack 99999999999999999999\n", 3, "'stack' is 4 to 1024 pages"));
    CHECK(refused(HEAD "priority 256\n", 3, "'priority' is 0 to 255"));
    CHECK(refused(HEAD "priority 1\npriority 2\n", 4, "a second 'priority'"));
    CHECK(refused(HEAD "resource irq\n", 3, "unknown resource 'irq'"));
    CHECK(refused(HEAD "resource msi\nresource msi\n", 4, "a second 'resource msi'"));

    static struct manifest m;
    static const char nul[] = "service a\nprogram a\narg x\0y\n";
    char scratch[sizeof nul];
    CHECK(!manifest_parse(&m, "f", nul, sizeof nul - 1, scratch, &error) && error.line == 3);

    // Too much of each.
    char big[2048];
    size_t n = (size_t)snprintf(big, sizeof big, HEAD);
    for (int i = 0; i <= MANIFEST_WIRES_MAX; i++)
        n += (size_t)snprintf(big + n, sizeof big - n, "use s%d\n", i);
    CHECK(refused(big, 3 + MANIFEST_WIRES_MAX, "too many 'use' and 'mount' lines"));
    n = (size_t)snprintf(big, sizeof big, HEAD "arg");
    for (int i = 0; i <= MANIFEST_ARGS_MAX; i++)
        n += (size_t)snprintf(big + n, sizeof big - n, " a");
    CHECK(refused(big, 3, "too many arguments"));
    for (int i = 0; i < 40; i++)
        n += (size_t)snprintf(big + n, sizeof big - n, " a");
    CHECK(refused(big, 3, "too many words"));
}

// ---- sets ----

static struct manifest set_store[12];
static const struct manifest *set[12];
static size_t set_size;
static uint16_t order[12];

static void add(const char *file, const char *text)
{
    static char scratch[12][512];
    CHECK(
        manifest_parse(&set_store[set_size], file, text, strlen(text), scratch[set_size], &error));
    set[set_size] = &set_store[set_size];
    set_size++;
}

static const char *const builtins[] = {"env", "proc"};
static const char *const remote[] = {"log", "missing"};
static struct manifest_world world = {
    .builtins = builtins, .builtin_count = 2, .remote = remote, .remote_count = 2};

static bool check(void)
{
    error = (struct manifest_error){};
    return manifest_set_check(set, set_size, &world, order, &error);
}

static bool set_refused(const char *file, unsigned line, const char *what)
{
    bool ok =
        !check() && error.line == line && !strcmp(error.file, file) && !strcmp(error.message, what);
    if (!ok)
        fprintf(stderr, "got %s:%u: %s\n", error.file, error.line, error.message);
    set_size = 0;
    return ok;
}

static void test_order(void)
{
    set_size = 0;
    add("shell", "service shell\nprogram sh\nuse env\nmount /proc proc\nmount /net net\n"
                 "mount /x gone optional\n");
    add("net", "service net\nprogram net\nexport per-client\nuse dev\n");
    add("app", "service clock\nprogram c\napp Clock\nuse net\ngrant net tcp\n");
    add("log", "service log\nprogram log\nexport\n");
    add("console", "service console\nprogram con\nearly\nuse dev\n");
    add("dev", "service dev\nprogram dev\nexport\nresource mmio\n");
    CHECK(check());
    // console is early and needs dev; then the remote set; the apps last.
    static const uint16_t want[] = {5, 4, 3, 1, 0, 2};
    CHECK(!memcmp(order, want, sizeof want));
    CHECK(manifest_set_find(set, set_size, "net") == 1 &&
          manifest_set_find(set, set_size, "proc") == -1);
    set_size = 0;
}

static void test_set_errors(void)
{
    add("one", "service a\nprogram a\n");
    add("two", "# x\nservice a\nprogram b\n");
    CHECK(set_refused("two", 2, "service 'a' is also defined at one:1"));
    add("one", "service env\nprogram a\n");
    CHECK(set_refused("one", 1, "'env' is the launcher's own"));
    static const char *const programs[] = {"a"};
    world.programs = programs;
    world.program_count = 1;
    add("one", "service x\nprogram a\n");
    add("two", "service y\nprogram b\n");
    CHECK(set_refused("two", 2, "no program 'b'"));
    world.programs = nullptr;
    add("one", "service a\nprogram a\nresource mmio\n");
    add("two", "service b\nprogram b\nresource mmio\n");
    CHECK(set_refused("two", 3, "'resource mmio' is already 'a''s"));
    add("one", "service a\nprogram a\nuse b\n");
    CHECK(set_refused("one", 3, "no service 'b'"));
    add("one", "service a\nprogram a\nmount /b b/x\n");
    add("two", "service b\nprogram b\n");
    CHECK(set_refused("one", 3, "service 'b' exports nothing"));
    // Optional does not excuse a service that is there and serves nothing.
    add("one", "service a\nprogram a\nuse b optional\n");
    add("two", "service b\nprogram b\n");
    CHECK(set_refused("one", 3, "service 'b' exports nothing"));
    add("one", "service a\nprogram a\nuse b\n");
    add("two", "service b\nprogram b\nexport\napp B\n");
    CHECK(set_refused("one", 3, "service 'b' is an app"));
    add("one", "service a\nprogram a\ngrant b w\n");
    CHECK(set_refused("one", 3, "'grant b' with no 'use' or 'mount' of it"));
    add("one", "service a\nprogram a\nuse b\ngrant b w\n");
    add("two", "service b\nprogram b\nexport\n");
    CHECK(set_refused("one", 4, "service 'b' is not per-client"));
    add("one", "service a\nprogram a\nuse env\ngrant env w\n");
    CHECK(set_refused("one", 4, "service 'env' is not per-client"));
    add("one", "service a\nprogram a\nuse b optional\ngrant b w\n");
    CHECK(check()); // absent: the grant goes with the use
    set_size = 0;
    add("one", "service a\nprogram a\nuse b\ngrant b proto=noise-ik role=server\n");
    add("two", "service b\nprogram b\nexport per-client\n");
    CHECK(check());
    set_size = 0;
    // A grant record holds 256 bytes of words, over all the lines for a service.
    static char text[512];
    static const char hundred[] = "0123456789012345678901234567890123456789012345678901234567890123"
                                  "456789012345678901234567890123456";
    static_assert(sizeof hundred == 101 - 3);
    snprintf(text, sizeof text, "service a\nprogram a\nuse b\ngrant b %s %s\ngrant b %s\n", hundred,
             hundred, "012345678901234567890123456789012345678901234567890123456789");
    add("one", text);
    add("two", "service b\nprogram b\nexport per-client\n");
    CHECK(set_refused("one", 5, "too many 'grant' words for 'b'"));
    // A node file is one service's (system §7.3).
    static const char *const nodes[] = {"node-key", "node-trust", "node-net"};
    for (unsigned i = 0; i < 3; i++) {
        static char one[96], two[96], want[64];
        snprintf(one, sizeof one, "service a\nprogram a\nresource %s\n", nodes[i]);
        snprintf(two, sizeof two, "service b\nprogram b\nresource %s\n", nodes[i]);
        snprintf(want, sizeof want, "'resource %s' is already 'a''s", nodes[i]);
        add("one", one);
        add("two", two);
        CHECK(set_refused("two", 3, want));
    }
    add("one", "service a\nprogram a\nresource node-key\nresource node-trust\n");
    add("two", "service b\nprogram b\nresource node-net\n");
    CHECK(check());
    set_size = 0;
    add("one", "service a\nprogram a\nexport\nuse a\n");
    CHECK(set_refused("one", 4, "services depend on each other: a -> a"));
    add("z", "service z\nprogram z\nuse a\n");
    add("one", "service a\nprogram a\nexport\nuse b\n");
    add("two", "service b\nprogram b\nexport\nuse c\n");
    add("three", "service c\nprogram c\nexport\nmount /a a optional\n");
    CHECK(set_refused("three", 4, "services depend on each other: a -> b -> c -> a"));
}

static void test_volume_app(void)
{
    static struct manifest m;
    static const char *const granted[] = {"fs", "net"};
#define APP "service notes\nprogram notes\napp Notes\n"
    CHECK(parse(&m, APP "arg a\nenv A=1\ndescribe d\nicon i\nexport\nsrv\nloads\nuse env\n"
                        "use net\nmount /data fs/volume create\ngrant net x\nrestart always\n"
                        "preferences\nstack 8\n"));
    CHECK(manifest_check_app(&m, "notes", granted, 2, &error));
    CHECK(!manifest_check_app(&m, "other", granted, 2, &error) && error.line == 1);
    CHECK(!manifest_check_app(&m, "notes", granted, 1, &error) && error.line == 12 &&
          strstr(error.message, "'net' isn't granted"));
    CHECK(parse(&m, HEAD) && !manifest_check_app(&m, "a", granted, 2, &error) &&
          strstr(error.message, "needs 'app'"));
    CHECK(parse(&m, "service a\nprogram b/a\napp A\n") &&
          !manifest_check_app(&m, "a", granted, 2, &error) && error.line == 2);
    static const char *const refusals[][2] = {
        {"resource launcher\n", "'resource'"},
        {"group system\n", "'group'"},
        {"early\n", "'early'"},
        {"push\n", "'push'"},
        {"priority 3\n", "'priority'"},
        {"export\nshutdown ctl q\n", "'shutdown'"},
    };
    for (unsigned i = 0; i < sizeof refusals / sizeof *refusals; i++) {
        char text[128];
        snprintf(text, sizeof text, APP "%s", refusals[i][0]);
        CHECK(parse(&m, text) && !manifest_check_app(&m, "notes", granted, 2, &error));
        CHECK(!strncmp(error.message, refusals[i][1], strlen(refusals[i][1])) &&
              error.line == (i == 5 ? 5u : 4u));
    }
}

int main(void)
{
    test_every_directive();
    test_parse_errors();
    test_order();
    test_set_errors();
    test_volume_app();
    return TEST_RESULT();
}
