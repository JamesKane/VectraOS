// SPDX-License-Identifier: BSD-2-Clause
#include <stdlib.h>
#include <string.h>
#include <rt/test.h>
#include "telemetry.h"

static const char page[] =
    "<p>16 files, 1,000 LOC, <span class=\"v\">7</span></p>\n"
    "<!-- vxc:note -->\n<!-- Tracker (commit 0000000, M00; .c/.h) -->\n<!-- /vxc:note -->\n"
    "<!-- vxc:head --><span class=\"accent-cyan\">1 LOC &middot; 0000000</span><!-- /vxc:head -->\n"
    "<!-- vxc:kernel -->\n"
    "<div class=\"loc-value\">1 <span>LOC</span></div>\n"
    "<div aria-valuemax=\"1\" aria-valuenow=\"1\"><div style=\"--pct: 1%\"></div>"
    "<span class=\"loc-pct\">1.0%</span></div>\n"
    "<div>core &middot; 1 files</div>\n"
    "<!-- /vxc:kernel -->\n"
    "<!-- vxc:drivers -->\n"
    "<div class=\"loc-value\">1 <span>LOC</span></div>\n"
    "<div aria-valuemax=\"1\" aria-valuenow=\"1\"><div style=\"--pct: 1%\"></div>"
    "<span class=\"loc-pct\">1.0%</span></div>\n"
    "<div>SMMUv3 &middot; 1 files</div>\n"
    "<!-- /vxc:drivers -->\n"
    "<!-- vxc:userland -->\n"
    "<div class=\"loc-value\">1 <span>LOC</span></div>\n"
    "<div aria-valuemax=\"1\" aria-valuenow=\"1\"><div style=\"--pct: 1%\"></div>"
    "<span class=\"loc-pct\">1.0%</span></div>\n"
    "<div>sys &middot; 1 files</div>\n"
    "<!-- /vxc:userland -->\n"
    "<!-- vxc:foot -->\n"
    "BOOT + SHARED:</span> <span class=\"v\">1</span>\n"
    "TESTS + MODELS:</span> <span class=\"v\">1</span>\n"
    "HOST VX:</span> <span class=\"v\">1</span>\n"
    "<span class=\"v-bright\">1 LOC</span>\n"
    "<!-- /vxc:foot -->\n"
    "<footer>1 files</footer>\n";

static void classification(void)
{
    static const struct {
        const char *path;
        enum tm_group group;
    } cases[] = {
        {"kernel/core/arm64/start.S", TM_KERNEL},
        {"kernel/abi/include/abi/abi.def", TM_KERNEL},
        {"kernel/base/test_ipc.c", TM_TESTS},
        {"lib/urt/include/urt/dl.h", TM_USERLAND},
        {"lib/ld/main.c", TM_USERLAND},
        {"services/nsd/main.c", TM_USERLAND},
        {"apps/shell/main.c", TM_USERLAND},
        {"drivers/virtio/blk.c", TM_DRIVERS},
        {"drivers/virtio/test_blk.c", TM_TESTS},
        {"boot/loader/loader.c", TM_SHARED},
        {"lib/sys/include/sys/sys.h", TM_USERLAND},
        {"lib/sysfake/fake.c", TM_TESTS},
        {"lib/rt/host/rt/test.h", TM_TESTS},
        {"tests/m3/plug/plug.c", TM_TESTS},
        {"tools/vx/main.c", TM_VX},
        {"lib/image/image.c", TM_VX},
        {"lib/rt/static.ld", TM_NOT_SOURCE},
        {"lib/rt/module", TM_NOT_SOURCE},
        {"docs/design/system.md", TM_NOT_SOURCE},
        {"vx", TM_NOT_SOURCE},
        {"tools/fuzz-wire.sh", TM_NOT_SOURCE},
        {"lib/node/node.idl", TM_USERLAND},
        {"lib/wire/codec.c", TM_USERLAND},
        {"lib/textrec/textrec.c", TM_SHARED},
        {"lib/idl/parse.c", TM_VX},
        {"lib/check/host/check/model.inc", TM_NOT_SOURCE},
        {"lib/urt/table.inc", TM_UNKNOWN},
        {"lib/newthing/a.c", TM_UNKNOWN},
        {"firmware/a.c", TM_UNKNOWN},
        {"kernel/core/a.s", TM_UNKNOWN},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        if (tm_classify(cases[i].path) != cases[i].group) {
            fprintf(stderr, "misclassified: %s\n", cases[i].path);
            CHECK(false);
        }
    }
}

static void rewriting(void)
{
    struct tm_counts c = {.lines = {15442, 0, 1438, 3568, 15684, 2737},
                          .files = {95, 0, 14, 1, 1, 1}};
    CHECK(tm_delivered(&c) == 16880 && tm_total(&c) == 38869);

    char *once = nullptr, *twice = nullptr;
    CHECK(!tm_rewrite(page, &c, "1aceee8", &once));
    if (!once)
        return;
    // Outside the markers, and between the numbers, nothing moves.
    static const char *const want[] = {
        "<p>16 files, 1,000 LOC, <span class=\"v\">7</span></p>\n<!-- vxc:note -->",
        "(commit 1aceee8, M00; .c/.h)",
        "\">16,880 LOC &middot; 1aceee8</span>",
        "\">15,442 <span>",
        "aria-valuemax=\"16880\" aria-valuenow=\"15442\"",
        "--pct: 91.5%\"",
        "\">91.5%<",
        "core &middot; 95 files",
        "--pct: 0%\"",
        "\">0.0%<",
        "SMMUv3 &middot; 0 files",
        "sys &middot; 14 files",
        "\">3,568</span>",
        "\">15,684</span>",
        "\">2,737</span>",
        "\">38,869 LOC<",
        "<!-- /vxc:foot -->\n<footer>1 files</footer>\n",
    };
    for (size_t i = 0; i < sizeof want / sizeof *want; i++) {
        if (!strstr(once, want[i])) {
            fprintf(stderr, "not in the page: %s\n", want[i]);
            CHECK(false);
        }
    }
    CHECK(!tm_rewrite(once, &c, "1aceee8", &twice));
    CHECK(twice && !strcmp(once, twice));
    free(once);
    free(twice);

    char *out = nullptr;
    const char *error = tm_rewrite("<p></p>", &c, "1aceee8", &out);
    CHECK(error && strstr(error, "vxc:note") && !out);

    // A marker that is there, around a value that is not.
    char broken[sizeof page];
    memcpy(broken, page, sizeof page);
    memcpy(strstr(broken, "v-bright"), "v-dimmed", 8);
    error = tm_rewrite(broken, &c, "1aceee8", &out);
    CHECK(error && strstr(error, "vxc:foot") && !out);
}

int main(void)
{
    classification();
    rewriting();
    return TEST_RESULT();
}
