// SPDX-License-Identifier: BSD-3-Clause

// The library first.c's library needs: a value its initializer sets, and
// thread-local storage of an alignment of its own. In C as first.c is.

static int value;
static _Thread_local _Alignas(64) char aligned[3] = {'x', 'y', 'z'};

__attribute__((constructor)) static void initialize(void) { value = 33; }

int second_value(void) { return value; }
const char *second_aligned(void) { return aligned; }
