// SPDX-License-Identifier: BSD-2-Clause
// The decoder's fuzz target (M3 exit criterion). Byte 0 picks what the rest is
// decoded as, byte 1 how many handles came with it. Beyond not reading or
// writing outside the message (the sanitizers), it checks that the encoding is
// canonical: whatever is accepted encodes again to the same bytes.
#include <stdlib.h>
#include <sysfake/fake.h>
#include "values.h"

static const struct wire_type *const shapes[] = {
    &all_everything_type,           &all_test_take_request_type, &all_test_take_reply_type,
    &all_test_tick_event_type,      &node_batch_request_type,    &node_batch_reply_type,
    &node_attach_ring_request_type, &node_changed_event_type,
};

#define SHAPES (sizeof shapes / sizeof *shapes)

static void require(bool ok)
{
    if (!ok)
        abort();
}

static void answer(void *ctx, const struct all_test_echo_request *request,
                   struct all_test_echo_responder *responder)
{
    (void)ctx;
    struct all_test_echo_reply reply = {.all = request->all};
    // Views of a request are good values to encode, unless too big with them.
    enum vx_status status = all_test_echo_respond(responder, &reply);
    require(status == VX_OK || status == VX_LIMIT);
    if (status != VX_OK)
        all_test_echo_fail(responder, -(int32_t)VX_LIMIT);
}

static enum vx_status discard(struct wire_server *s, struct wire_return *to,
                              struct wire_message *reply)
{
    (void)s;
    (void)reply;
    to->token.value = 0;
    return VX_OK;
}

// Handles that are only numbers here: nothing is called on them that matters.
static void fill(struct wire_handles *set, uint32_t count)
{
    set->count = count;
    for (uint32_t i = 0; i < count; i++)
        set->handle[i].value = i + 1;
}

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size);

int LLVMFuzzerTestOneInput(const uint8_t *input, size_t size)
{
    if (size < 2 || size - 2 > WIRE_MAX)
        return 0;
    unsigned shape = input[0] % (SHAPES + 2);
    uint32_t handles = input[1] % (WIRE_HANDLES + 1);
    size -= 2;
    // Exactly its size, so that one byte too far is seen.
    uint8_t *data = malloc(size ? size : 1);
    memcpy(data, input + 2, size);
    struct wire_message m = {.data = data, .size = size, .capacity = size};
    fill(&m.handles, handles);
    static uint8_t again[WIRE_MAX] __attribute__((aligned(8)));

    if (shape == SHAPES) { // the dispatcher
        static const struct wire_server_ops ops = {discard};
        static struct wire_server server = {.ops = &ops, .tx = again, .tx_capacity = WIRE_MAX};
        static const struct all_test_server_ops test = {.echo = answer};
        struct wire_return to = {.token = {1}};
        // Calls of handlers that are missing are answered as unsupported.
        all_test_dispatch(&test, nullptr, &server, &to, &m);
    } else if (shape == SHAPES + 1) { // error replies
        int32_t code;
        struct wire_header header;
        if (!wire_decode_header(&m, &header) && !wire_decode_error(&m, &all_problem_type, &code)) {
            struct wire_message n = {.data = again, .capacity = WIRE_MAX};
            require(!wire_encode_error(&n, header.txid, header.ordinal, code));
        }
    } else {
        struct wire_header header;
        void *body;
        if (!wire_decode_header(&m, &header) && !wire_decode_body(&m, shapes[shape], &body)) {
            struct wire_handles from = {};
            fill(&from, handles);
            struct wire_message n = {.data = again, .capacity = WIRE_MAX};
            // An event may not be given handles; its type takes none.
            require(!wire_encode(&n, &header, shapes[shape], body, &from));
            require(n.size == size && !memcmp(again, input + 2, size));
            require(n.handles.count == handles);
        }
    }
    free(data);
    return 0;
}
