// SPDX-License-Identifier: BSD-2-Clause
#include <pushcheck/pushcheck.h>
#include <rt/test.h>
#include <string.h>

static bool refused(const char *text)
{
    static char scratch[1024];
    static struct manifest m;
    struct manifest_error error;
    if (!manifest_parse(&m, "t", text, strlen(text), scratch, &error)) {
        printf("%s: %s\n", text, error.message);
        CHECK(false);
    }
    return push_manifest_refused(&m, "p") != nullptr;
}

#define HEAD "service p\nprogram p\n"

int main(void)
{
    CHECK(!refused(HEAD));
    CHECK(!refused(HEAD "use log\n"));
    CHECK(!refused(HEAD "use net\ngrant net dial tcp!*!80 listen 8080\n"));
    CHECK(refused("service q\nprogram q\n"));
    static const char *const bad[] = {
        "resource node-key\n",
        "resource node-trust\n",
        "resource node-net\n",
        "resource launcher\n",
        "resource machine\n",
        "resource bootfs\n",
        "resource mmio\n",
        "resource debuglog\n",
        "use gate\n",
        "use factotum\n",
        "use factotum\ngrant factotum proto=noise-ik role=server\n",
        "use devmgr\n",
        "mount /dev devmgr/dev\n",
        "mount /bin bootfs/bin\n",
        "use proc\n",
        "export\n",
        "loads\n",
        "until\n",
        "restart always\n",
        "use net\ngrant net inspect\n",
        "use net\ngrant net dial inspect\n",
        "use net\ngrant net listen 80 dial inspect\n",
        "use net\nuse net as other\n",
        "use log\nuse log as other\n",
        "use net\ngrant net listen\n",
        "use net\ngrant net listen *\n",
        "use net\ngrant net listen 17019\n",
    };
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        char text[256];
        snprintf(text, sizeof text, HEAD "%s", bad[i]);
        CHECK(refused(text));
    }
    return TEST_RESULT();
}
