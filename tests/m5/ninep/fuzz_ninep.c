// SPDX-License-Identifier: BSD-2-Clause
// The 9P codec, and an export's server fed a hostile client's stream and a tree
// that answers anything (tools/fuzz-9p.sh).
#include <stdlib.h>
#include <string.h>
#include <nineexport/nineexport.h>

static bool taken[1024];
static unsigned held;

static uint32_t node_new(void *ctx)
{
    (void)ctx;
    for (unsigned i = 2; i < 1024; i++) {
        if (!taken[i]) {
            taken[i] = true;
            held++;
            return i;
        }
    }
    return 0;
}

static void node_drop(void *ctx, uint32_t n)
{
    (void)ctx;
    if (n >= 1024 || !taken[n])
        abort(); // dropped twice, or never bound
    taken[n] = false;
    held--;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);
int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    static struct nx x;
    static uint8_t out[NX_MSIZE];
    static struct nx_answer a;
    struct ninep_msg m;
    uint8_t *one = malloc(size ? size : 1); // its end is guarded
    memcpy(one, data, size);
    (void)ninep_decode(one, size, &m);
    free(one);

    memset(taken, 0, sizeof taken);
    taken[1] = true;
    held = 0;
    static const struct nx_config config = {.node_new = node_new, .node_drop = node_drop};
    nx_init(&x, &config, 1, (struct ninep_qid){NINEP_QTDIR, 0, 1});
    while (size) {
        int64_t n = ninep_frame(data, size, NX_MSIZE);
        if (n <= 0)
            break;
        uint8_t *message = malloc((size_t)n);
        memcpy(message, data, (size_t)n);
        data += n;
        size -= (size_t)n;
        size_t length = 0;
        struct nx_request r;
        enum nx_step step = nx_message(&x, message, (size_t)n, out, &length, &r);
        free(message);
        // The tree's answers come from what follows the message.
        while (step == NX_CALL) {
            memset(&a, 0, sizeof a);
            uint8_t how = size ? *data : 0;
            if (size)
                data++, size--;
            if (how & 0x80)
                a.error = how & 0x7f;
            a.qid = a.entry.qid = (struct ninep_qid){how & 1 ? NINEP_QTDIR : 0, 0, how};
            a.entry.name = (struct ninep_str){"n", 1};
            static const uint8_t bytes[NX_MSIZE];
            a.data = bytes;
            a.length = how * 64u;
            a.count = how % (NX_ENTRIES + 1);
            for (unsigned i = 0; i < a.count; i++)
                a.entries[i] = a.entry;
            step = nx_answer(&x, &a, out, &length, &r);
        }
        if (step == NX_CLOSE)
            break;
        if (length > NX_MSIZE || ninep_decode(out, length, &m) != NINEP_OK)
            abort(); // a reply that is not a message
    }
    nx_reset(&x);
    if (held)
        abort(); // a node lost
    return 0;
}
