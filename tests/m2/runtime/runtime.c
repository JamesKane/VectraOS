// SPDX-License-Identifier: BSD-2-Clause
// The user runtime, launched by userboot: the startup block, the heap, threads
// and thread-local storage. Only operations M1 has. Exits 0 if all is well.
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

enum { THREADS = 6, ROUNDS = 200, KEPT = 16 };

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("runtime-test: line %d failed", __LINE__);                                    \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

// Initialized and not, and one more aligned than the thread pointer needs.
static _Thread_local uint64_t tls_value = 0x1234567890;
static _Thread_local uint64_t tls_zero;
static _Thread_local char tls_text[16] = "initial";
static _Thread_local alignas(64) uint32_t tls_aligned = 7;

static void check_startup(void)
{
    EXPECT(vx_self().value != 0);
    EXPECT(vx_startup_handle(VX_START_BOOT_IMAGE).value != 0);
    const char *name = vx_arg(0);
    EXPECT(name && strlen(name) == 12 && !memcmp(name, "runtime-test", 12));
    EXPECT(!vx_arg(1));
}

static bool filled(const uint8_t *p, size_t n, uint8_t with)
{
    for (size_t i = 0; i < n; i++) {
        if (p[i] != with)
            return false;
    }
    return true;
}

// Blocks of many sizes, held and freed out of order; no two overlap.
static void churn_heap(uint32_t seed)
{
    uint8_t *kept[KEPT] = {};
    size_t size[KEPT] = {};
    for (unsigned i = 0; i < ROUNDS; i++) {
        unsigned k = (seed + i * 7) % KEPT;
        if (kept[k]) {
            EXPECT(filled(kept[k], size[k], (uint8_t)(seed + k)));
            vx_free(kept[k]);
        }
        size[k] = (size_t)1 << (i % 17); // to past the largest small block
        size[k] += (seed + i) % 31;
        kept[k] = vx_alloc(size[k]);
        EXPECT(kept[k] && (uintptr_t)kept[k] % 16 == 0 && filled(kept[k], size[k], 0));
        if (kept[k])
            memset(kept[k], (int)(seed + k), size[k]);
        else
            size[k] = 0;
    }
    for (unsigned k = 0; k < KEPT; k++) {
        EXPECT(!kept[k] || filled(kept[k], size[k], (uint8_t)(seed + k)));
        vx_free(kept[k]);
    }
}

static void check_heap(void)
{
    churn_heap(1);
    EXPECT(!vx_alloc(SIZE_MAX));
    EXPECT(!vx_alloc((size_t)1 << 40)); // past the budget
    // Freed large blocks come back: more than the budget in all.
    for (unsigned i = 0; i < 100; i++) {
        uint8_t *p = vx_alloc((size_t)1 << 20);
        EXPECT(p != nullptr);
        if (p)
            p[0] = p[(1 << 20) - 1] = 1;
        vx_free(p);
    }
}

static _Atomic uint32_t arrived;
static uint64_t *tls_of[THREADS];

static int worker(void *arg)
{
    unsigned n = (unsigned)(uintptr_t)arg;
    EXPECT(tls_value == 0x1234567890 && tls_zero == 0 && tls_aligned == 7);
    EXPECT(!memcmp(tls_text, "initial", 8));
    EXPECT((uintptr_t)&tls_aligned % 64 == 0);
    EXPECT(vx_thread_id() == vx_thread_self());
    tls_value = n;
    tls_zero = n * 3;
    tls_aligned = n;
    tls_of[n] = &tls_value;
    // All alive at once, so that their blocks are different ones.
    arrived++;
    while (arrived < THREADS)
        vx_yield();
    for (unsigned i = 0; i < 100; i++) {
        vx_yield();
        EXPECT(tls_value == n && tls_zero == n * 3 && tls_aligned == n);
    }
    churn_heap(100 + n);
    return (int)n + 10;
}

static void check_threads(void)
{
    struct vx_thread t[THREADS];
    tls_value = 99;
    memcpy(tls_text, "changed", 8);
    for (unsigned i = 0; i < THREADS; i++)
        EXPECT(vx_thread_spawn(&t[i], worker, (void *)(uintptr_t)i, nullptr) == VX_OK);
    for (unsigned i = 0; i < THREADS; i++) {
        EXPECT(vx_thread_join(&t[i]) == (int)i + 10);
        for (unsigned k = 0; k < i; k++)
            EXPECT(tls_of[i] != tls_of[k]);
        EXPECT(tls_of[i] != &tls_value);
    }
    EXPECT(tls_value == 99 && tls_zero == 0 && !memcmp(tls_text, "changed", 8));
}

static int nothing(void *arg)
{
    (void)arg;
    return tls_value == 0x1234567890 ? -5 : 1;
}

// Stacks are given back: more threads over time than there are slots.
static void check_reuse(void)
{
    const struct vx_thread_options options = {.stack_size = 4096 * 4};
    for (unsigned i = 0; i < 300; i++) {
        struct vx_thread t;
        enum vx_status status = vx_thread_spawn(&t, nothing, nullptr, &options);
        EXPECT(status == VX_OK);
        if (status != VX_OK)
            return;
        EXPECT(vx_thread_join(&t) == -5);
    }
}

int vx_main(void)
{
    check_startup();
    check_heap();
    check_threads();
    check_reuse();
    return failures ? 1 : 0;
}
