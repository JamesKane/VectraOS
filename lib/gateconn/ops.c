// SPDX-License-Identifier: BSD-2-Clause
#include <rt/string.h>
#include <gateconn/gateconn.h>

#define ANY (GW_WORDS_MAX - 1)
#define T GW_ROLE_TERMINAL
#define A GW_ROLE_ADMIN

static const struct gc_op_info ops[GC_OPS] = {
    [GC_OP_STATUS] = {"status", T, 0, 0, false, false},
    [GC_OP_LOG] = {"log", T, 0, 0, false, false},
    [GC_OP_PANIC_RECORD] = {"panic-record", T, 0, 0, false, false},
    [GC_OP_PUSH] = {"push", A, 1, ANY, true, false},
    [GC_OP_RUN] = {"run", A, 1, ANY, true, false},
    [GC_OP_WARMBOOT] = {"warmboot", A, 0, ANY, false, true},
    [GC_OP_REBOOT] = {"reboot", A, 0, 2, false, true},
    [GC_OP_UPDATE] = {"update", A, 1, ANY, true, true},
    [GC_OP_UPDATE_LOADER] = {"update-loader", A, 0, ANY, true, true},
    [GC_OP_COMMIT] = {"commit", A, 1, 1, false, true},
    [GC_OP_ROLLBACK] = {"rollback", A, 0, 0, false, true},
    [GC_OP_TRUST] = {"trust", A, 3, 3, false, true},
    [GC_OP_UNTRUST] = {"untrust", A, 1, 1, false, true},
    [GC_OP_EXPORT] = {"export", T, 1, 1, true, false},
};

const struct gc_op_info *gc_op_info(enum gc_op op)
{
    return op < GC_OPS ? &ops[op] : nullptr;
}

bool gc_op_parse(const struct gw_request *r, enum gc_op *op)
{
    for (unsigned i = 0; i < GC_OPS; i++) {
        if (strcmp(r->word[0], ops[i].name) != 0)
            continue;
        unsigned args = r->count - 1;
        if (args < ops[i].min_args || args > ops[i].max_args)
            return false;
        *op = (enum gc_op)i;
        return true;
    }
    return false;
}
