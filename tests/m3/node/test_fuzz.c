// SPDX-License-Identifier: BSD-2-Clause
// Runs the fuzz target over seeded random scripts and mutations of real
// requests, the same ones every time. tools/fuzz-node.sh runs it guided by
// coverage, from the seeds this writes.
#include <stdio.h>
#include <rt/test.h>
#include "fuzz_node.c"

static uint64_t state = 0x9e3779b97f4a7c15;

static uint64_t random64(void)
{
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

enum { INPUT = 4096 };

// A mode 1 input: the requests of a random script, as bytes.
static size_t raw_seed(uint8_t *out)
{
    static struct node_builder b;
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8))), noise[512];
    size_t size = 3;
    out[0] = 1;
    out[1] = out[2] = 0;
    for (unsigned k = 0; k < 8; k++) {
        for (size_t i = 0; i < sizeof noise; i++)
            noise[i] = (uint8_t)random64();
        script = noise;
        left = sizeof noise;
        node_build(&b);
        for (unsigned n = 1 + byte() % 4; n; n--)
            add_op(&b);
        struct node_batch_request body = {{b.count, b.op}};
        struct wire_message m = {.data = data, .capacity = sizeof data};
        if (wire_encode(&m,
                        &(struct wire_header){
                            .txid = 1, .kind = WIRE_REQUEST, .ordinal = node_methods[0].ordinal},
                        node_methods[0].request, &body, nullptr) ||
            size + 2 + m.size > INPUT)
            continue;
        out[size++] = (uint8_t)m.size;
        out[size++] = (uint8_t)(m.size >> 8);
        memcpy(out + size, data, m.size);
        size += m.size;
    }
    return size;
}

int main(int argc, char **argv)
{
    static uint8_t input[INPUT], seed[INPUT];
    if (argc > 1) { // write seeds, for the coverage-guided run
        for (unsigned i = 0; i < 64; i++) {
            size_t n = INPUT / 4;
            if (i % 2)
                n = raw_seed(input);
            else
                for (size_t k = 0; k < n; k++)
                    input[k] = k ? (uint8_t)random64() : 0;
            if (i % 2 == 0)
                input[1] = 0;
            char path[512];
            snprintf(path, sizeof path, "%s/seed-%u", argv[1], i);
            FILE *f = fopen(path, "wb");
            require(f && fwrite(input, 1, n, f) == n && !fclose(f));
        }
        return 0;
    }
    const char *rounds_text = getenv("VX_FUZZ_ROUNDS");
    uint32_t rounds = rounds_text ? (uint32_t)strtoul(rounds_text, nullptr, 10) : 20000;
    for (uint32_t round = 0; round < rounds; round++) {
        size_t n = 16 + random64() % (INPUT / 2);
        for (size_t k = 0; k < n; k++)
            input[k] = (uint8_t)random64();
        input[0] = 0;
        if (round % 4)
            input[1] = 0; // one in four runs short of memory
        LLVMFuzzerTestOneInput(input, n);
    }
    // The script reaches every operation's success.
    static unsigned total[NODE_OP_CLUNK + 1];
    for (uint32_t round = 0; round < rounds; round++) {
        size_t n = raw_seed(seed);
        memcpy(input, seed, n);
        for (uint64_t changes = random64() % 4; changes; changes--) {
            size_t at = 1 + random64() % (n - 1);
            uint64_t r = random64();
            if (r % 3 == 0)
                input[at] ^= (uint8_t)(1u << (r >> 8) % 8);
            else if (r % 3 == 1)
                input[at] = (uint8_t)(r >> 8);
            else if (at + 8 <= n)
                memset(input + at, r >> 8 & 1 ? 0xff : 0, 8);
        }
        LLVMFuzzerTestOneInput(input, n);
    }
    for (unsigned i = 0; i < 3 * rounds; i++) {
        size_t n = 512 + random64() % (INPUT - 512);
        for (size_t k = 0; k < n; k++)
            input[k] = (uint8_t)random64();
        input[0] = input[1] = input[2] = 0;
        LLVMFuzzerTestOneInput(input, n);
        for (unsigned op = 1; op <= NODE_OP_CLUNK; op++)
            total[op] += ran[op];
        memset(ran, 0, sizeof ran);
        if (i > rounds / 2)
            break;
    }
    for (unsigned op = 1; op <= NODE_OP_CLUNK; op++) {
        if (getenv("VX_FUZZ_STATS"))
            fprintf(stderr, "op %u ran %u\n", op, total[op]);
        require(total[op]);
    }
    return 0;
}
