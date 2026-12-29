// SPDX-License-Identifier: BSD-2-Clause
// Runs the fuzz target over seeded mutations of valid messages, the same ones
// every time. tools/fuzz-wire.sh runs it guided by coverage, and writes the
// same seeds there.
#include <stdio.h>
#include <rt/test.h>
#include "fuzz_wire.c"

static uint64_t state = 0x9e3779b97f4a7c15;

static uint64_t random64(void)
{
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

enum { SEEDS = 16, SEED_MAX = 4096 };

static uint8_t seeds[SEEDS][SEED_MAX];
static size_t seed_size[SEEDS], seed_count;

static void seed(unsigned shape, uint32_t handles, const struct wire_message *m)
{
    if (seed_count == SEEDS || m->size > SEED_MAX - 2)
        abort();
    seeds[seed_count][0] = (uint8_t)shape;
    seeds[seed_count][1] = (uint8_t)handles;
    memcpy(seeds[seed_count] + 2, m->data, m->size);
    seed_size[seed_count++] = m->size + 2;
}

static void make(unsigned shape, const void *value, struct wire_handles *from, uint64_t ordinal)
{
    static uint8_t data[SEED_MAX] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    bool dispatch = shape == SHAPES;
    const struct wire_type *type = dispatch ? &all_test_echo_request_type : shapes[shape];
    require(!wire_encode(&m,
                         &(struct wire_header){.txid = 1, .kind = WIRE_REQUEST, .ordinal = ordinal},
                         type, value, from));
    seed(shape, m.handles.count, &m);
    m.handles.count = 0; // only numbers
}

static void make_seeds(void)
{
    make(0, everything(), nullptr, 1);
    struct wire_handles from = {};
    fill(&from, 2);
    struct all_holder holder = {.kept = {2}, .number = 1};
    make(1, &(struct all_test_take_request){.first = {1}, .holder = &holder}, &from, 1);
    fill(&from, 1);
    make(2, &(struct all_test_take_reply){.back = {1}, .number = 1}, &from, 1);
    make(3, &(struct all_test_tick_event){.text = STR("t"), .shapes = everything()->shapes},
         nullptr, 1);
    static const struct wire_string names[] = {STR("usr"), STR("lib")};
    static const struct node_op_walk walk = {0, 1, {2, names}};
    static const struct node_op_write write = {
        1, 0, {3, (const uint8_t *)"abc"}, NODE_IO_FLAGS_WAIT};
    static const int64_t mtime = 5;
    static const struct node_op_setstat setstat = {.fid = 1, .mtime = &mtime};
    static const struct node_value_boolean yes = {true};
    static const struct node_op_setattr setattr = {
        1, STR("k"), {.tag = NODE_VALUE_BOOLEAN, .boolean = &yes}};
    static const struct node_op ops[] = {{.tag = NODE_OP_WALK, .walk = &walk},
                                         {.tag = NODE_OP_WRITE, .write = &write},
                                         {.tag = NODE_OP_SETSTAT, .setstat = &setstat},
                                         {.tag = NODE_OP_SETATTR, .setattr = &setattr}};
    make(4, &(struct node_batch_request){.ops = {4, ops}}, nullptr, 1);
    static const struct node_qid qid = {1, 2, NODE_KIND_FILE};
    static const struct node_outcome_walk walked = {{1, &qid}};
    static const struct node_attribute attribute = {STR("k"),
                                                    {.tag = NODE_VALUE_BOOLEAN, .boolean = &yes}};
    static const struct node_stat stat = {
        {1, 2, NODE_KIND_DIRECTORY}, STR("n"), 3, 4, {1, &attribute}};
    static const struct node_outcome_readdir listed = {{1, &stat}, true};
    static const struct node_outcome outcomes[] = {
        {.tag = NODE_OUTCOME_WALK, .walk = &walked},
        {.tag = NODE_OUTCOME_READDIR, .readdir = &listed},
        {.tag = NODE_OUTCOME_CLUNK}};
    static const struct node_failure failure = {3, NODE_ERROR_DENIED};
    fill(&from, 1);
    make(5, &(struct node_batch_reply){{3, outcomes}, &failure, {1}}, &from, 1);
    fill(&from, 3);
    make(6, &(struct node_attach_ring_request){1, {1}, {2}, {3}, 16, 4096}, &from, 1);
    make(7, &(struct node_changed_event){1, 2, NODE_CHANGE_KIND_CREATED, STR("x")}, nullptr, 1);
    // For the dispatcher: a request it runs.
    struct all_test_echo_request echo = {.all = *everything()};
    for (uint32_t i = 0; i < all_test_protocol.method_count; i++) {
        if (all_test_methods[i].request == &all_test_echo_request_type)
            make(SHAPES, &echo, nullptr, all_test_methods[i].ordinal);
    }
    static uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    require(!wire_encode_error(&m, 1, 2, ALL_PROBLEM_LATER));
    seed(SHAPES + 1, 0, &m);
}

int main(int argc, char **argv)
{
    vx_fake_reset();
    make_seeds();
    if (argc > 1) { // write the seeds, for the coverage-guided run
        for (size_t i = 0; i < seed_count; i++) {
            char path[512];
            snprintf(path, sizeof path, "%s/seed-%zu", argv[1], i);
            FILE *f = fopen(path, "wb");
            require(f && fwrite(seeds[i], 1, seed_size[i], f) == seed_size[i] && !fclose(f));
        }
        return 0;
    }
    for (size_t i = 0; i < seed_count; i++)
        LLVMFuzzerTestOneInput(seeds[i], seed_size[i]);
    static uint8_t input[SEED_MAX];
    for (unsigned round = 0; round < 200000; round++) {
        size_t which = random64() % seed_count, size = seed_size[which];
        memcpy(input, seeds[which], size);
        for (uint64_t changes = 1 + random64() % 4; changes; changes--) {
            size_t at = 2 + random64() % (size - 2);
            uint64_t r = random64();
            switch (r % 6) {
            case 0:
                input[at] ^= (uint8_t)(1u << (r >> 8) % 8);
                break;
            case 1:
                input[at] = (uint8_t)(r >> 8);
                break;
            case 2: // a marker or a count
                at &= ~(size_t)7;
                at = at < 2 ? 2 : at + 2 > size ? size - 1 : at + 2;
                for (size_t k = 0; k < 8 && at + k < size; k++)
                    input[at + k] = r >> 8 & 1 ? 0xff : 0;
                break;
            case 3: // cut
                if (size > 24)
                    size -= 8;
                break;
            case 4:
                input[1] = (uint8_t)(r >> 8);
                break;
            default: // eight bytes from elsewhere
                if (size >= 18) {
                    size_t from = 2 + (r >> 8) % ((size - 2) / 8) * 8;
                    size_t to = 2 + (r >> 32) % ((size - 2) / 8) * 8;
                    memmove(input + to, input + from, 8);
                }
            }
        }
        LLVMFuzzerTestOneInput(input, size);
    }
    return 0;
}
