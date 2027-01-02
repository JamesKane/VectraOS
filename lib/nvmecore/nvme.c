// SPDX-License-Identifier: BSD-2-Clause
// The controller and its queues (M07-1 §4). A command reaches a queue through
// put() alone, which asks the gate about the bytes it is about to copy.
#include <nvme/nvme.h>
#include <rt/string.h>

// The command before the doorbell that covers it, and an entry after the phase
// that says it is new.
static inline void write_barrier(void)
{
#if __STDC_HOSTED__
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
#elif defined(__aarch64__)
    __asm__ volatile("dsb st" ::: "memory");
#else
    __asm__ volatile("sfence" ::: "memory");
#endif
}

static inline void read_barrier(void)
{
#if __STDC_HOSTED__
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
#elif defined(__aarch64__)
    __asm__ volatile("dmb oshld" ::: "memory");
#else
    __asm__ volatile("lfence" ::: "memory");
#endif
}

enum : uint32_t {
    REG_CAP = 0x00,
    REG_VS = 0x08,
    REG_CC = 0x14,
    REG_CSTS = 0x1c,
    REG_AQA = 0x24,
    REG_ASQ = 0x28,
    REG_ACQ = 0x30,
    DOORBELLS = 0x1000,
};
#define CC_EN 1u
#define CC_SHN (3u << 14)
#define CC_SHN_NORMAL (1u << 14)
// 64-byte submissions, 16-byte completions, 4 KiB pages, the NVM command set.
#define CC_VALUES (6u << 16 | 4u << 20)
#define CSTS_RDY 1u
#define CSTS_CFS 2u
#define CSTS_SHST (3u << 2)
#define CSTS_SHST_DONE (2u << 2)
#define POLL_US 100u
#define SHUTDOWN_MS 1000u

static uint32_t read32(const struct nvme *n, uint32_t at)
{
    return n->hw.read32(n->hw.ctx, at);
}

static void write32(const struct nvme *n, uint32_t at, uint32_t v)
{
    n->hw.write32(n->hw.ctx, at, v);
}

static uint64_t read64(const struct nvme *n, uint32_t at)
{
    return read32(n, at) | (uint64_t)read32(n, at + 4) << 32;
}

static void write64(const struct nvme *n, uint32_t at, uint64_t v)
{
    write32(n, at, (uint32_t)v);
    write32(n, at + 4, (uint32_t)(v >> 32));
}

bool nvme_gone(const struct nvme *n)
{
    return read32(n, REG_CSTS) == UINT32_MAX;
}

bool nvme_failed(const struct nvme *n)
{
    return read32(n, REG_CSTS) & CSTS_CFS;
}

static uint64_t now(const struct nvme *n)
{
    return n->hw.now_ns(n->hw.ctx);
}

static uint64_t after(const struct nvme *n, uint32_t timeout_ms)
{
    return now(n) + (uint64_t)timeout_ms * 1000000;
}

// Until (CSTS & mask) is want, looked at every 100 us and no later than `until`.
// A failed controller ends the wait where `failing` says so.
static bool wait_status(const struct nvme *n, uint32_t mask, uint32_t want, bool failing,
                        uint64_t until)
{
    for (;;) {
        uint32_t csts = read32(n, REG_CSTS);
        if (csts == UINT32_MAX)
            return false;
        if ((csts & mask) == want)
            return true;
        if (now(n) >= until || (failing && (csts & CSTS_CFS)))
            return false;
        n->hw.sleep_us(n->hw.ctx, POLL_US);
    }
}

// A wait on CSTS.RDY: no longer than CAP.TO says, and not past `until`.
static uint64_t ready_by(const struct nvme *n, uint64_t until)
{
    uint32_t to = (uint32_t)(read64(n, REG_CAP) >> 24 & 0xff) * 500 + 500;
    uint64_t by = after(n, to);
    return by < until ? by : until;
}

static bool disable_by(struct nvme *n, uint64_t until)
{
    uint64_t by = ready_by(n, until);
    uint32_t cc = read32(n, REG_CC);
    if (cc == UINT32_MAX)
        return false;
    if (cc & CC_EN) {
        // A controller still coming up is not turned off until it is up (or has
        // failed, when it may be).
        if (!wait_status(n, CSTS_RDY, CSTS_RDY, true, by) && !nvme_failed(n))
            return false;
        write32(n, REG_CC, cc & ~(CC_EN | CC_SHN));
    }
    return wait_status(n, CSTS_RDY, 0, false, by);
}

bool nvme_disable(struct nvme *n, uint32_t timeout_ms)
{
    return disable_by(n, after(n, timeout_ms));
}

// ---- queues ----

static void put32_at(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v;
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static void put64_at(uint8_t *p, uint64_t v)
{
    put32_at(p, (uint32_t)v);
    put32_at(p + 4, (uint32_t)(v >> 32));
}

static uint32_t doorbell(const struct nvme *n, const struct nvme_queue *q, bool completion)
{
    return DOORBELLS + (2 * q->id + (completion ? 1 : 0)) * n->stride;
}

// The one way a command reaches a queue: the gate is asked about these bytes.
static bool put(struct nvme *n, struct nvme_queue *q, const uint8_t sqe[NVME_SQE], uint32_t length)
{
    bool admin = !q->id;
    if (admin ? !nvme_gate_admin(sqe)
              : !nvme_gate_io(&n->gate, sqe, n->identity.block_size, length))
        return false;
    uint8_t *ring = admin ? n->page.admin_sq.at : n->page.io_sq.at;
    memcpy(ring + (size_t)q->tail * NVME_SQE, sqe, NVME_SQE);
    q->tail = (q->tail + 1) % n->entries;
    write_barrier();
    write32(n, doorbell(n, q, false), q->tail);
    return true;
}

// The next entry of q's completion queue, if the controller has posted it.
static bool next(struct nvme *n, struct nvme_queue *q, uint16_t *cid, uint16_t *sq,
                 uint16_t *status)
{
    const volatile uint32_t *entry =
        (const volatile uint32_t *)(const void *)((q->id ? n->page.io_cq.at : n->page.admin_cq.at) +
                                                  (size_t)q->head * NVME_CQE);
    uint32_t dw3 = entry[3];
    if ((dw3 >> 16 & 1) != q->phase)
        return false;
    read_barrier();
    dw3 = entry[3];
    *cid = (uint16_t)dw3;
    *sq = (uint16_t)(entry[2] >> 16);
    *status = (uint16_t)(dw3 >> 17 & 0x7fff);
    if (++q->head == n->entries) {
        q->head = 0;
        q->phase ^= 1;
    }
    return true;
}

// An admin command, polled to its end.
static bool admin(struct nvme *n, uint8_t opcode, uint32_t nsid, uint64_t prp, uint32_t cdw10,
                  uint32_t cdw11, uint64_t until)
{
    uint8_t sqe[NVME_SQE] = {[0] = opcode};
    put32_at(sqe + 4, nsid);
    put64_at(sqe + 24, prp);
    put32_at(sqe + 40, cdw10);
    put32_at(sqe + 44, cdw11);
    if (!put(n, &n->admin, sqe, 0))
        return false;
    uint16_t cid = 0, sq = 0, status = 0;
    for (;;) {
        if (next(n, &n->admin, &cid, &sq, &status))
            break;
        if (now(n) >= until || nvme_failed(n))
            return false;
        n->hw.sleep_us(n->hw.ctx, POLL_US);
    }
    write32(n, doorbell(n, &n->admin, true), n->admin.head);
    return !cid && !sq && !status;
}

// ---- bring-up ----

static void text(char *out, const uint8_t *from, unsigned n)
{
    while (n && (from[n - 1] == ' ' || !from[n - 1]))
        n--;
    for (unsigned i = 0; i < n; i++)
        out[i] = from[i] >= 0x20 && from[i] <= 0x7e ? (char)from[i] : '?';
    out[n] = 0;
}

static uint64_t get_le(const uint8_t *p, unsigned bytes)
{
    uint64_t v = 0;
    while (bytes--)
        v = v << 8 | p[bytes];
    return v;
}

static const char *identify(struct nvme *n, uint16_t vendor, uint64_t until,
                            struct nvme_identity *out)
{
    const uint8_t *id = n->page.identify.at;
    uint64_t at = n->page.identify.address;
    *out = (struct nvme_identity){};

    memset(n->page.identify.at, 0, NVME_PAGE);
    if (!admin(n, NVME_ADMIN_IDENTIFY, 0, at, 1, 0, until))
        return "Identify Controller failed";
    read_barrier();
    // The data came by the controller's DMA: another vendor there means it did
    // not reach this memory.
    if (get_le(id, 2) != vendor)
        return "Identify's vendor is not the function's: its DMA did not reach memory";
    text(out->serial, id + 4, 20);
    text(out->model, id + 24, 40);
    text(out->firmware, id + 64, 8);
    // A power of two of pages, 0 for no limit.
    if (id[77] && id[77] < 5)
        return "its transfers are too small";
    out->cache = id[525] & 1;

    if (!admin(n, NVME_ADMIN_IDENTIFY, 0, at, 2, 0, until))
        return "no list of its namespaces";
    read_barrier();
    out->nsid = (uint32_t)get_le(id, 4);
    if (!out->nsid || out->nsid == UINT32_MAX)
        return "it has no namespace";

    if (!admin(n, NVME_ADMIN_IDENTIFY, out->nsid, at, 0, 0, until))
        return "Identify Namespace failed";
    read_barrier();
    out->blocks = get_le(id, 8);
    const uint8_t *format = id + 128 + 4 * (id[26] & 0xf);
    unsigned shift = format[2];
    // No metadata, no protection information, and no format past the first 16.
    if ((id[26] & 0x60) || get_le(format, 2) || (id[29] & 7) || (shift != 9 && shift != 12))
        return "its blocks are not of a kind this driver knows";
    out->block_size = 1u << shift;
    memcpy(out->nguid, id + 104, 16);
    memcpy(out->eui64, id + 120, 8);
    if (!out->blocks || out->blocks > UINT64_MAX / out->block_size)
        return "its size is not believable";
    return nullptr;
}

static bool same_namespace(const struct nvme_identity *a, const struct nvme_identity *b)
{
    return a->nsid == b->nsid && a->blocks == b->blocks && a->block_size == b->block_size &&
           !memcmp(a->nguid, b->nguid, sizeof a->nguid) &&
           !memcmp(a->eui64, b->eui64, sizeof a->eui64) && !strcmp(a->serial, b->serial);
}

static const char *enable(struct nvme *n, uint16_t vendor, uint64_t until)
{
    memset(n->page.admin_sq.at, 0, NVME_PAGE);
    memset(n->page.admin_cq.at, 0, NVME_PAGE);
    memset(n->page.io_sq.at, 0, NVME_PAGE);
    memset(n->page.io_cq.at, 0, NVME_PAGE);
    n->admin = (struct nvme_queue){.id = 0, .phase = 1};
    n->io = (struct nvme_queue){.id = 1, .phase = 1};
    n->busy = 0;
    write_barrier();

    write32(n, REG_AQA, (n->entries - 1) << 16 | (n->entries - 1));
    write64(n, REG_ASQ, n->page.admin_sq.address);
    write64(n, REG_ACQ, n->page.admin_cq.address);
    write32(n, REG_CC, CC_VALUES);
    write32(n, REG_CC, CC_VALUES | CC_EN);
    if (!wait_status(n, CSTS_RDY, CSTS_RDY, true, ready_by(n, until)))
        return "it did not become ready";

    struct nvme_identity found;
    const char *why = identify(n, vendor, until, &found);
    if (why)
        return why;
    if (n->identity.nsid && !same_namespace(&n->identity, &found))
        return "its namespace is not what it was";
    n->identity = found;

    uint32_t size = (n->entries - 1) << 16 | 1;
    if (!admin(n, NVME_ADMIN_SET_FEATURES, 0, 0, NVME_FEATURE_QUEUES, 0, until))
        return "it gives no I/O queue";
    // Contiguous, interrupting, on vector 0; and its completions to queue 1.
    if (!admin(n, NVME_ADMIN_CREATE_CQ, 0, n->page.io_cq.address, size, 3, until) ||
        !admin(n, NVME_ADMIN_CREATE_SQ, 0, n->page.io_sq.address, size, 1u << 16 | 1, until))
        return "no I/O queue";
    return nullptr;
}

const char *nvme_bring_up(struct nvme *n, uint16_t vendor, uint32_t timeout_ms)
{
    uint64_t cap = read64(n, REG_CAP);
    if (cap == UINT64_MAX)
        return "its registers read all ones";
    if (!(cap >> 37 & 1))
        return "no NVM command set";
    if (cap >> 48 & 0xf)
        return "it does not take 4 KiB pages";
    uint32_t most = (uint32_t)(cap & 0xffff) + 1;
    uint32_t entries = most < NVME_QUEUE ? most : NVME_QUEUE;
    // After a reset too: the driver's own queue is as deep as the first said.
    if (n->identity.nsid && entries != n->entries)
        return "its queues are not what they were";
    n->entries = entries;
    if (n->entries < 2)
        return "its queues are too short";
    n->depth = n->entries - 1 < NVME_SLOTS ? n->entries - 1 : NVME_SLOTS;
    n->stride = 4u << (cap >> 32 & 0xf);
    // The doorbells of queues 0 and 1.
    if (n->hw.limit < DOORBELLS || (n->hw.limit - DOORBELLS) / 4 < n->stride)
        return "its doorbells are not all mapped";

    // All of it ends by then, whatever the controller does (§4.1).
    uint64_t until = after(n, timeout_ms);
    if (!disable_by(n, until))
        return "it does not turn off";
    const char *why = enable(n, vendor, until);
    if (why)
        (void)disable_by(n, until);
    return why;
}

// ---- I/O ----

// The data pointers of `length` bytes over the segments: PRP1 the first address,
// then a page each. False: the memory cannot be said so.
static bool pointers(struct nvme *n, unsigned slot, const struct vx_segment *segment,
                     unsigned segments, uint32_t length, uint64_t *prp1, uint64_t *prp2)
{
    uint64_t page[NVME_MAX_PAGES];
    unsigned pages = 0;
    uint64_t left = length;
    for (unsigned i = 0; i < segments && left; i++) {
        uint64_t at = segment[i].address;
        uint64_t take = segment[i].length < left ? segment[i].length : left;
        // Only the first may begin inside a page, and only the last end in one.
        if (!take || (i ? at % NVME_PAGE : at % 4) || at + take < at ||
            (take < left && (at + take) % NVME_PAGE))
            return false;
        while (take) {
            uint64_t in = NVME_PAGE - at % NVME_PAGE;
            in = in < take ? in : take;
            if (pages == NVME_MAX_PAGES)
                return false;
            page[pages++] = at;
            at += in;
            take -= in;
            left -= in;
        }
    }
    if (left || !pages)
        return false;
    uint8_t *list = n->page.lists.at + (size_t)slot * NVME_LIST_BYTES;
    memset(list, 0, NVME_LIST_BYTES);
    *prp1 = page[0];
    *prp2 = 0;
    if (pages == 2) {
        *prp2 = page[1];
    } else if (pages > 2) {
        for (unsigned p = 1; p < pages; p++)
            put64_at(list + (size_t)(p - 1) * 8, page[p]);
        *prp2 = n->page.lists.address + (uint64_t)slot * NVME_LIST_BYTES;
    }
    return true;
}

enum nvme_sent nvme_submit(struct nvme *n, unsigned slot, uint8_t opcode, uint64_t lba,
                           const struct vx_segment *segment, unsigned segments, uint32_t length)
{
    if (slot >= n->depth || n->busy & 1u << slot)
        return NVME_INVALID;
    uint8_t sqe[NVME_SQE] = {[0] = opcode, [2] = (uint8_t)slot};
    put32_at(sqe + 4, n->identity.nsid);
    if (opcode == NVME_IO_READ || opcode == NVME_IO_WRITE) {
        uint64_t prp1 = 0, prp2 = 0;
        if (!length || length % n->identity.block_size ||
            length / n->identity.block_size > 0x10000 ||
            !pointers(n, slot, segment, segments, length, &prp1, &prp2))
            return NVME_INVALID;
        put64_at(sqe + 24, prp1);
        put64_at(sqe + 32, prp2);
        put64_at(sqe + 40, lba);
        put32_at(sqe + 48, length / n->identity.block_size - 1);
    } else if (length) {
        return NVME_INVALID;
    }
    if (!put(n, &n->io, sqe, length))
        return NVME_DENIED;
    n->busy |= 1u << slot;
    return NVME_SENT;
}

enum nvme_reaped nvme_reap(struct nvme *n, unsigned *slot, uint16_t *status)
{
    uint16_t cid, sq;
    if (!next(n, &n->io, &cid, &sq, status))
        return NVME_NOTHING;
    write32(n, doorbell(n, &n->io, true), n->io.head);
    if (sq != 1 || cid >= n->depth || !(n->busy & 1u << cid))
        return NVME_BAD;
    n->busy &= ~(1u << cid);
    *slot = cid;
    return NVME_DONE;
}

bool nvme_shutdown(struct nvme *n)
{
    uint32_t cc = read32(n, REG_CC);
    if (cc != UINT32_MAX && (cc & CC_EN)) {
        write32(n, REG_CC, (cc & ~CC_SHN) | CC_SHN_NORMAL);
        (void)wait_status(n, CSTS_SHST, CSTS_SHST_DONE, true, after(n, SHUTDOWN_MS));
    }
    return nvme_disable(n, SHUTDOWN_MS);
}
