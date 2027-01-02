// SPDX-License-Identifier: BSD-2-Clause
// A SHA-256 of each partition and of the partition tables of every disk with a
// GPT, printed. Taken before the board's disks are first written by this system
// and again after: all but the ESP and the record partition must be equal
// (M07-1; M7's page). It reads and nothing else.
//
//   survey: block0 part 1 2048-206847 sha256=...
//   survey: block0 tables sha256=...
//   survey: done
#include <drvclass/block.h>
#include <node/client.h>
#include <ns/ns.h>
#include <port/kit.h>
#include <rt/format.h>
#include <rt/string.h>
#include <sha256/sha256.h>
#include <slot/slot.h>
#include <urt/runtime.h>

#define PAGES PORT_PAGES
#define CHUNK (PAGES * VX_PAGE_SIZE)
#define DIR "/svc/devmgr/dev/block"
#define SAID_EVERY (UINT64_C(16) << 30) // bytes, between two lines of progress
#define NAMES 8

struct disk {
    const char *name;
    struct port port;
    unsigned buffer[2];
    uint8_t *at[2];
    uint64_t blocks, block;
    uint32_t want[2]; // blocks asked for, into each buffer
    bool done[2];
};

static bool submit(struct disk *d, unsigned which, uint64_t first, uint32_t count)
{
    d->want[which] = count;
    return port_submit(&d->port, BLOCK_OP_READ, first, d->buffer[which], 0,
                       (uint32_t)(count * d->block), which);
}

// Until buffer `which` is read. A drive ends its reads in any order: the other
// buffer's, if it ends first, is kept for its turn.
static bool waited(struct disk *d, unsigned which)
{
    while (!d->done[which]) {
        struct queue_cqe done = {};
        if (!port_wait(&d->port, &done, 0) || done.tag > 1 || done.status ||
            done.count != d->want[done.tag] * d->block) {
            vx_print("survey: %s: a read failed, status %d", d->name, done.status);
            return false;
        }
        d->done[done.tag] = true;
    }
    d->done[which] = false;
    return true;
}

// Blocks first to last into the hash: one read ahead of what is being hashed.
static bool hash_range(struct disk *d, struct sha256 *sum, uint64_t first, uint64_t last)
{
    uint32_t most = (uint32_t)(CHUNK / d->block);
    uint64_t next = first, left = last - first + 1, done = 0, said = SAID_EVERY;
    uint32_t count[2] = {};
    unsigned turn = 0;
    for (unsigned i = 0; i < 2 && next <= last; i++) {
        count[i] = last - next + 1 < most ? (uint32_t)(last - next + 1) : most;
        if (!submit(d, i, next, count[i]))
            return false;
        next += count[i];
    }
    while (left) {
        if (!waited(d, turn))
            return false;
        sha256_update(sum, d->at[turn], count[turn] * d->block);
        left -= count[turn];
        done += count[turn] * d->block;
        if (done >= said) {
            vx_print("survey: %s: %llu GiB of this range", d->name,
                     (unsigned long long)(done >> 30));
            said += SAID_EVERY;
        }
        if (next <= last) {
            count[turn] = last - next + 1 < most ? (uint32_t)(last - next + 1) : most;
            if (!submit(d, turn, next, count[turn]))
                return false;
            next += count[turn];
        }
        turn ^= 1;
    }
    return true;
}

static void say(struct sha256 *sum, const char *disk, const char *what)
{
    uint8_t out[32];
    char hex[65];
    sha256_final(sum, out);
    for (unsigned i = 0; i < 32; i++) {
        hex[2 * i] = "0123456789abcdef"[out[i] >> 4];
        hex[2 * i + 1] = "0123456789abcdef"[out[i] & 15];
    }
    hex[64] = 0;
    vx_print("survey: %s %s sha256=%s", disk, what, hex);
}

// False: it could not be read as far as it should have been.
static bool survey(struct disk *d)
{
    static uint8_t entries[SLOT_GPT_TABLE_MAX + VX_PAGE_SIZE];
    uint32_t bs = (uint32_t)d->block;
    if (!submit(d, 0, 1, 1) || !waited(d, 0))
        return false;
    struct slot_gpt gpt;
    if (!slot_gpt_header(d->at[0], bs, 1, d->blocks - 1, &gpt)) {
        vx_print("survey: %s: no partition table it reads", d->name);
        return true;
    }
    uint64_t bytes = (uint64_t)gpt.count * gpt.entry_size;
    uint32_t table = (uint32_t)((bytes + bs - 1) / bs);
    if (bytes > SLOT_GPT_TABLE_MAX || table > CHUNK / bs || !submit(d, 0, gpt.table, table) ||
        !waited(d, 0))
        return false;
    memcpy(entries, d->at[0], bytes);

    // The tables: both copies, and the protective record before them.
    struct sha256 sum;
    sha256_init(&sum);
    if (!hash_range(d, &sum, 0, gpt.table + table - 1) ||
        !hash_range(d, &sum, d->blocks - 1 - table, d->blocks - 1))
        return false;
    say(&sum, d->name, "tables");

    static const uint8_t none[16];
    for (uint32_t i = 0; i < gpt.count; i++) {
        const uint8_t *e = entries + (size_t)i * gpt.entry_size;
        if (!memcmp(e, none, 16))
            continue;
        uint64_t first, last;
        memcpy(&first, e + 32, 8);
        memcpy(&last, e + 40, 8);
        if (first > last || last >= d->blocks)
            return false;
        char what[80];
        vx_snprintf(what, sizeof what, "part %u %llu-%llu", i + 1, (unsigned long long)first,
                    (unsigned long long)last);
        vx_print("survey: %s %s: reading", d->name, what);
        sha256_init(&sum);
        if (!hash_range(d, &sum, first, last))
            return false;
        say(&sum, d->name, what);
    }
    return true;
}

struct names {
    char name[NAMES][16];
    unsigned count;
};

static void see(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    struct names *n = ctx;
    size_t length = strlen(name);
    if (length > 5 && !memcmp(name, "block", 5) && length < sizeof n->name[0] && n->count < NAMES)
        memcpy(n->name[n->count++], name, length + 1);
}

static uint64_t now(void)
{
    const volatile struct vx_support *s = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = s->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    ticks = __builtin_ia32_rdtsc();
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    // The drivers take a while; those there after ten seconds are all.
    static struct names names;
    for (unsigned turn = 0; turn < 100; turn++) {
        names.count = 0;
        (void)ns_list(ns, DIR, see, &names);
        struct handle never = {};
        uint64_t bits;
        if (vx_signal_create(&never) == VX_OK)
            (void)vx_signal_wait(never, 1, now() + UINT64_C(100000000), 0, &bits);
        vx_close(&never);
    }
    bool all = names.count > 0;
    for (unsigned i = 0; i < names.count; i++) {
        static struct disk d;
        memset(&d, 0, sizeof d);
        d.name = names.name[i];
        char path[64];
        vx_snprintf(path, sizeof path, DIR "/%s", d.name);
        struct handle service = {};
        uint64_t flags = 0;
        bool ok = !ns_connect(ns, path, &service) && !port_open(&d.port, vx_self(), service) &&
                  !port_info(&d.port, &d.blocks, &d.block, &flags) &&
                  !port_buffer(&d.port, PAGES, &d.buffer[0], &d.at[0]) &&
                  !port_buffer(&d.port, PAGES, &d.buffer[1], &d.at[1]) &&
                  (d.block == 512 || d.block == 4096) && survey(&d);
        if (!ok)
            vx_print("survey: %s: could not be read", d.name);
        all = all && ok;
        port_close(&d.port);
        vx_close(&service);
    }
    vx_print("survey: %s", all ? "done" : "incomplete");
    return 0;
}
