// SPDX-License-Identifier: BSD-2-Clause
// Against a model controller that keeps what the spec says it keeps, reaches
// only the memory it was told of, and fails the test on a write outside the
// blocks it is told may change (M07-1 §7).
#include <nvme/nvme.h>
#include <rt/string.h>
#include <rt/test.h>
#include <slot/slot.h>

#define BASE UINT64_C(0x40000000) // where the model sees the memory
#define MEMORY_PAGES 128
#define DISK_BYTES (4u << 20)

static struct {
    uint32_t cc, csts, aqa;
    uint64_t asq, acq, isq, icq;
    uint32_t isize, asize, dstrd, mqes, to;
    uint32_t asq_head, acq_tail, isq_head, icq_tail, aphase, iphase;
    uint32_t wait_ready, sleeps;       // CSTS.RDY follows CC.EN after this many sleeps
    bool never_ready, never_off, held; // held: I/O is not run until asked
    bool made_cq, made_sq;
    uint32_t block_size;
    uint8_t mdts, vwc, flbas, dps;
    uint16_t metadata;
    uint16_t vendor;
    uint8_t nguid;
    // What may be written; the test fails on any other.
    struct nvme_range allow[NVME_RANGES];
    unsigned allows;
    unsigned writes, refused_opcodes;
    uint16_t next_status;
    unsigned shutdowns;
} m;

static uint8_t memory[MEMORY_PAGES * NVME_PAGE];
static uint8_t disk[DISK_BYTES];

static uint8_t *at(uint64_t address, uint64_t length)
{
    bool inside = address >= BASE && address - BASE <= sizeof memory &&
                  length <= sizeof memory - (address - BASE);
    CHECK(inside);
    return inside ? memory + (address - BASE) : memory;
}

static uint32_t get32(const uint8_t *p)
{
    uint32_t v;
    memcpy(&v, p, 4);
    return v;
}

static uint64_t get64(const uint8_t *p)
{
    uint64_t v;
    memcpy(&v, p, 8);
    return v;
}

static void put16(uint8_t *p, uint16_t v)
{
    memcpy(p, &v, 2);
}

static void put32(uint8_t *p, uint32_t v)
{
    memcpy(p, &v, 4);
}

static void put64(uint8_t *p, uint64_t v)
{
    memcpy(p, &v, 8);
}

static void complete(uint64_t cq, uint32_t entries, uint32_t *tail, uint32_t *phase, uint16_t cid,
                     uint16_t sq, uint16_t status)
{
    uint8_t *e = at(cq + (uint64_t)*tail * NVME_CQE, NVME_CQE);
    put32(e + 8, (uint32_t)sq << 16);
    put32(e + 12, cid | *phase << 16 | (uint32_t)status << 17);
    if (++*tail == entries) {
        *tail = 0;
        *phase ^= 1;
    }
}

static void identify(uint64_t to, uint32_t cns, uint32_t nsid)
{
    uint8_t *p = at(to, NVME_PAGE);
    memset(p, 0, NVME_PAGE);
    if (cns == 1) {
        put16(p, m.vendor);
        memcpy(p + 4, "SERIAL1             ", 20);
        memcpy(p + 24, "Model disk                              ", 40);
        p[77] = m.mdts;
        p[525] = m.vwc;
    } else if (cns == 2) {
        put32(p, 1);
    } else {
        CHECK(cns == 0 && nsid == 1);
        put64(p, sizeof disk / m.block_size);
        p[26] = m.flbas;
        p[29] = m.dps;
        put16(p + 128 + 4 * (m.flbas & 0xf), m.metadata);
        p[128 + 4 * (m.flbas & 0xf) + 2] = m.block_size == 4096 ? 12 : 9;
        p[104] = m.nguid;
    }
}

static void admin_command(const uint8_t *s)
{
    uint8_t opcode = s[0];
    uint16_t cid = (uint16_t)(get32(s) >> 16), status = 0;
    uint64_t prp = get64(s + 24);
    uint32_t cdw10 = get32(s + 40), cdw11 = get32(s + 44);
    switch (opcode) {
    case 0x06:
        identify(prp, cdw10, get32(s + 4));
        break;
    case 0x09:
        CHECK(cdw10 == 7 && !cdw11);
        break;
    case 0x05:
        CHECK((cdw10 & 0xffff) == 1 && cdw11 == 3);
        m.icq = prp;
        m.isize = (cdw10 >> 16) + 1;
        m.made_cq = true;
        break;
    case 0x01:
        CHECK(m.made_cq && (cdw10 & 0xffff) == 1 && cdw11 == 0x10001);
        m.isq = prp;
        m.made_sq = true;
        break;
    default:
        m.refused_opcodes++;
        CHECK(!"an admin command the driver must never send");
        status = 1;
    }
    complete(m.acq, m.asize, &m.acq_tail, &m.aphase, cid, 0, status);
}

// The bytes the command's data pointers name, in order.
static void transfer(const uint8_t *s, uint8_t *data, uint32_t length, bool to_disk)
{
    uint64_t prp1 = get64(s + 24), prp2 = get64(s + 32), page = prp1;
    const uint8_t *list = nullptr;
    uint32_t done = 0;
    for (unsigned n = 0; done < length; n++) {
        if (n) {
            CHECK(!(page % NVME_PAGE) || !"a later entry inside a page");
        }
        uint32_t in = (uint32_t)(NVME_PAGE - page % NVME_PAGE);
        in = in < length - done ? in : length - done;
        uint8_t *here = at(page, in);
        memcpy(to_disk ? data + done : here, to_disk ? here : data + done, in);
        done += in;
        if (done == length)
            break;
        if (!n && length - done <= NVME_PAGE) {
            page = prp2;
        } else {
            if (!n)
                list = at(prp2, (length - done + NVME_PAGE - 1) / NVME_PAGE * 8);
            page = get64(list + (size_t)n * 8);
        }
    }
}

static void io_command(const uint8_t *s)
{
    uint8_t opcode = s[0];
    uint16_t cid = (uint16_t)(get32(s) >> 16), status = m.next_status;
    m.next_status = 0;
    CHECK(!s[1] && get32(s + 4) == 1);
    if (opcode == 1 || opcode == 2) {
        uint64_t lba = get64(s + 40);
        uint32_t count = (get32(s + 48) & 0xffff) + 1;
        uint64_t blocks = sizeof disk / m.block_size;
        if (opcode == 1) {
            // Every block written is one that may be.
            for (uint64_t b = lba; b < lba + count; b++) {
                bool may = false;
                for (unsigned i = 0; i < m.allows; i++)
                    may |= b >= m.allow[i].first && b <= m.allow[i].last;
                CHECK(may);
            }
            m.writes++;
        }
        if (lba >= blocks || count > blocks - lba)
            status = 0x80;
        else if (!status)
            transfer(s, disk + lba * m.block_size, count * m.block_size, opcode == 1);
    } else if (opcode != 0) {
        CHECK(!"an I/O command the driver must never send");
        status = 1;
    }
    complete(m.icq, m.isize, &m.icq_tail, &m.iphase, cid, 1, status);
}

static uint32_t io_tail;

static void run_io(void)
{
    while (m.isq_head != io_tail) {
        uint8_t s[NVME_SQE];
        memcpy(s, at(m.isq + (uint64_t)m.isq_head * NVME_SQE, NVME_SQE), sizeof s);
        m.isq_head = (m.isq_head + 1) % m.isize;
        io_command(s);
    }
}

static uint32_t model_read(void *, uint32_t offset)
{
    uint64_t cap = m.mqes | (uint64_t)m.to << 24 | (uint64_t)m.dstrd << 32 | UINT64_C(1) << 37;
    switch (offset) {
    case 0x00:
        return (uint32_t)cap;
    case 0x04:
        return (uint32_t)(cap >> 32);
    case 0x14:
        return m.cc;
    case 0x1c:
        return m.csts;
    default:
        return 0;
    }
}

static void controller_reset(void)
{
    m.asq_head = m.acq_tail = m.isq_head = m.icq_tail = io_tail = 0;
    m.aphase = m.iphase = 1;
    m.made_cq = m.made_sq = false;
    m.isq = m.icq = 0;
}

static void model_write(void *, uint32_t offset, uint32_t v)
{
    bool enabled = m.cc & 1;
    switch (offset) {
    case 0x14:
        if ((v >> 14 & 3) == 1 && enabled) {
            m.shutdowns++;
            m.csts |= 2u << 2;
        }
        m.cc = v;
        if (enabled != (v & 1))
            m.sleeps = 0;
        if (!m.wait_ready) {
            if (v & 1 && !m.never_ready)
                m.csts |= 1;
            if (!(v & 1) && !m.never_off) {
                m.csts = 0;
                controller_reset();
            }
        }
        if (!enabled && (v & 1))
            m.asize = (m.aqa & 0xfff) + 1;
        break;
    // The admin queue's registers are written while it is off, only.
    case 0x24:
        CHECK(!enabled);
        m.aqa = v;
        break;
    case 0x28:
        CHECK(!enabled);
        m.asq = (m.asq & ~UINT64_C(0xffffffff)) | v;
        break;
    case 0x2c:
        CHECK(!enabled);
        m.asq = (m.asq & 0xffffffff) | (uint64_t)v << 32;
        break;
    case 0x30:
        CHECK(!enabled);
        m.acq = (m.acq & ~UINT64_C(0xffffffff)) | v;
        break;
    case 0x34:
        CHECK(!enabled);
        m.acq = (m.acq & 0xffffffff) | (uint64_t)v << 32;
        break;
    default:
        if (offset < 0x1000)
            break;
        uint32_t stride = 4u << m.dstrd, which = (offset - 0x1000) / stride;
        CHECK((offset - 0x1000) % stride == 0 && (m.csts & 1));
        if (which == 0) {
            while (m.asq_head != v) {
                uint8_t s[NVME_SQE];
                memcpy(s, at(m.asq + (uint64_t)m.asq_head * NVME_SQE, NVME_SQE), sizeof s);
                m.asq_head = (m.asq_head + 1) % m.asize;
                admin_command(s);
            }
        } else if (which == 2) {
            CHECK(m.made_sq);
            io_tail = v;
            if (!m.held)
                run_io();
        }
    }
}

static uint64_t clock_ns;

static uint64_t model_now(void *)
{
    return clock_ns += 1000; // reading it takes a little
}

static void model_sleep(void *, uint32_t us)
{
    clock_ns += (uint64_t)us * 1000;
    if (++m.sleeps < m.wait_ready || !m.wait_ready)
        return;
    if ((m.cc & 1) && !m.never_ready) {
        m.csts |= 1;
    } else if (!(m.cc & 1) && !m.never_off && (m.csts & 1)) {
        m.csts = 0;
        controller_reset();
    }
}

static struct nvme_page page(unsigned n)
{
    return (struct nvme_page){memory + n * NVME_PAGE, BASE + n * NVME_PAGE};
}

// A fresh model and a controller struct over it.
static void fresh(struct nvme *n)
{
    memset(&m, 0, sizeof m);
    memset(memory, 0x5a, sizeof memory);
    m.mqes = 1023;
    m.to = 20;
    m.block_size = 512;
    m.mdts = 7;
    m.vwc = 1;
    m.vendor = 0x1b36;
    m.aphase = m.iphase = 1;
    *n = (struct nvme){
        .hw = {model_read, model_write, model_sleep, model_now, nullptr, 0x2000},
        .page = {page(0), page(1), page(2), page(3), page(4), page(5)},
    };
}

static void allow_all(struct nvme *n)
{
    n->gate = (struct nvme_gate){.nsid = 1, .ranges = 1, .range = {{0, DISK_BYTES / 512 - 1}}};
    m.allow[0] = n->gate.range[0];
    m.allows = 1;
}

static void test_bring_up(void)
{
    struct nvme n;
    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    CHECK(n.identity.block_size == 512 && n.identity.blocks == DISK_BYTES / 512);
    CHECK(n.identity.cache && n.identity.nsid == 1 && !strcmp(n.identity.model, "Model disk"));
    CHECK(n.entries == 32 && n.depth == 16 && m.made_sq);

    // Firmware left it running, with queues of its own: off before anything.
    fresh(&n);
    m.cc = 1;
    m.csts = 1;
    m.asq = 0xdead000;
    m.wait_ready = 3;
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));

    // And still coming up: not turned off until it is up.
    fresh(&n);
    m.cc = 1;
    m.wait_ready = 3;
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));

    fresh(&n);
    m.cc = 1;
    m.csts = 1;
    m.never_off = true;
    CHECK(nvme_bring_up(&n, 0x1b36, 100));
    CHECK(!nvme_disable(&n, 100));

    fresh(&n);
    m.never_ready = true;
    CHECK(nvme_bring_up(&n, 0x1b36, 100));

    fresh(&n);
    CHECK(nvme_bring_up(&n, 0x144d, 8000)); // another vendor's Identify
    CHECK(!(m.cc & 1));
    fresh(&n);
    m.mdts = 4;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000));
    fresh(&n);
    m.metadata = 8;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000));
    fresh(&n);
    m.dps = 1;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000));
    fresh(&n);
    m.flbas = 3;
    m.block_size = 4096;
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000) && n.identity.block_size == 4096);
    fresh(&n);
    n.hw.limit = 0x1008;
    m.dstrd = 4;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000));

    // Short queues: no more at the controller than its queue holds.
    fresh(&n);
    m.mqes = 7;
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000) && n.entries == 8 && n.depth == 7);

    // A reset: the namespace must be what it was.
    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    m.nguid = 1;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000));
    // Nor may its queues be shorter.
    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    m.mqes = 7;
    CHECK(nvme_bring_up(&n, 0x1b36, 8000) && n.depth == 16);

    // A controller that never comes up is given up on in the time allowed.
    fresh(&n);
    m.never_ready = true;
    uint64_t began = clock_ns;
    CHECK(nvme_bring_up(&n, 0x1b36, 2000));
    CHECK(clock_ns - began < UINT64_C(2100000000));

    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    CHECK(nvme_shutdown(&n) && m.shutdowns == 1 && !(m.cc & 1) && !m.csts);
}

// ---- data ----

// The buffer's pages are scattered in the model's memory: 32 of them from 16,
// in two runs and in reverse.
static unsigned scattered(uint32_t offset, uint32_t length, struct vx_segment *out)
{
    static const unsigned run[3][2] = {{60, 3}, {40, 13}, {16, 16}};
    uint64_t begin = 0;
    unsigned count = 0;
    for (unsigned i = 0; i < 3; i++) {
        uint64_t bytes = (uint64_t)run[i][1] * NVME_PAGE;
        if (length && offset < begin + bytes) {
            uint64_t skip = offset > begin ? offset - begin : 0;
            uint64_t take = bytes - skip < length ? bytes - skip : length;
            out[count++] = (struct vx_segment){BASE + (uint64_t)run[i][0] * NVME_PAGE + skip, take};
            offset += (uint32_t)take;
            length -= (uint32_t)take;
        }
        begin += bytes;
    }
    return count;
}

static void fill(const struct vx_segment *segment, unsigned segments, uint8_t seed)
{
    uint8_t v = seed;
    for (unsigned i = 0; i < segments; i++)
        for (uint64_t k = 0; k < segment[i].length; k++)
            *at(segment[i].address + k, 1) = v += 7;
}

static bool holds(const struct vx_segment *segment, unsigned segments, const uint8_t *want)
{
    for (unsigned i = 0; i < segments; i++) {
        if (memcmp(at(segment[i].address, segment[i].length), want, segment[i].length))
            return false;
        want += segment[i].length;
    }
    return true;
}

static void test_data(uint32_t block_size)
{
    struct nvme n;
    fresh(&n);
    m.block_size = block_size;
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    allow_all(&n);
    n.gate.range[0].last = DISK_BYTES / block_size - 1;
    m.allow[0] = n.gate.range[0];

    uint32_t state = 1;
    for (unsigned turn = 0; turn < 3000; turn++) {
        state = state * 1103515245 + 12345;
        uint32_t offset = (state >> 8) % 256 * 512, length, slot = turn % n.depth;
        state = state * 1103515245 + 12345;
        length = ((state >> 8) % (32 * NVME_PAGE / block_size) + 1) * block_size;
        if (offset + length > 32 * NVME_PAGE)
            length = (32 * NVME_PAGE - offset) / block_size * block_size;
        if (!length)
            continue;
        struct vx_segment segment[3];
        unsigned segments = scattered(offset, length, segment);
        uint64_t lba = turn % (DISK_BYTES / block_size - length / block_size);
        fill(segment, segments, (uint8_t)turn);
        CHECK(nvme_submit(&n, slot, NVME_IO_WRITE, lba, segment, segments, length) == NVME_SENT);
        unsigned done;
        uint16_t status;
        CHECK(nvme_reap(&n, &done, &status) == NVME_DONE && done == slot && !status);
        CHECK(holds(segment, segments, disk + lba * block_size));
        memset(memory + 16 * NVME_PAGE, 0, sizeof memory - 16 * NVME_PAGE);
        CHECK(nvme_submit(&n, slot, NVME_IO_READ, lba, segment, segments, length) == NVME_SENT);
        CHECK(nvme_reap(&n, &done, &status) == NVME_DONE && !status);
        CHECK(holds(segment, segments, disk + lba * block_size));
        if (vx_test_failures)
            return;
    }

    struct vx_segment bad[2] = {{BASE + 16 * NVME_PAGE + 2, 512}};
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 1, block_size) == NVME_INVALID);
    // A piece that ends inside a page, and one that begins there.
    bad[0] = (struct vx_segment){BASE + 16 * NVME_PAGE, 512};
    bad[1] = (struct vx_segment){BASE + 18 * NVME_PAGE, 8192};
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 2, 8192) == NVME_INVALID);
    bad[0].length = 4096;
    bad[1].address += 512;
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 2, 8192) == NVME_INVALID);
    // Shorter than the request, longer than a request may be, and no request.
    bad[0] = (struct vx_segment){BASE + 16 * NVME_PAGE, 4096};
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 1, 8192) == NVME_INVALID);
    bad[0].length = 33 * NVME_PAGE;
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 1, 33 * NVME_PAGE) == NVME_INVALID);
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 1, 0) == NVME_INVALID);
    CHECK(nvme_submit(&n, 0, NVME_IO_READ, 0, bad, 1, block_size + 4) == NVME_INVALID);
    CHECK(nvme_submit(&n, 0, NVME_IO_FLUSH, 0, nullptr, 0, 0) == NVME_SENT);
    CHECK(nvme_submit(&n, 0, NVME_IO_FLUSH, 0, nullptr, 0, 0) == NVME_INVALID); // its slot is taken
    CHECK(nvme_submit(&n, n.depth, NVME_IO_FLUSH, 0, nullptr, 0, 0) == NVME_INVALID);
}

// ---- the gate ----

static void test_gate_commands(void)
{
    struct nvme n;
    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    const struct nvme_gate g = {
        .nsid = 1, .ranges = 3, .range = {{100, 199}, {300, 300}, {1300, 1300}}};
    unsigned admins = 0, ios = 0;
    for (unsigned op = 0; op < 256; op++) {
        uint8_t s[NVME_SQE] = {[0] = (uint8_t)op};
        s[40] = 7;
        admins += nvme_gate_admin(s);
        s[40] = 0;
        put32(s + 4, 1);
        put64(s + 40, 100);
        bool ok = nvme_gate_io(&g, s, 512, 512);
        CHECK(!ok || op == NVME_IO_READ || op == NVME_IO_WRITE);
        ios += ok;
    }
    CHECK(admins == 4 && ios == 2);

    uint8_t s[NVME_SQE] = {[0] = NVME_ADMIN_SET_FEATURES};
    s[40] = 0x0d; // a host memory buffer
    CHECK(!nvme_gate_admin(s));
    put32(s + 40, 0x80000007u); // saved
    CHECK(!nvme_gate_admin(s));

    // Writes a block each side of every range, and across them.
    for (uint64_t lba = 0; lba < 1500; lba++) {
        for (unsigned count = 1; count <= 3; count++) {
            uint8_t w[NVME_SQE] = {[0] = NVME_IO_WRITE};
            put32(w + 4, 1);
            put64(w + 40, lba);
            put32(w + 48, count - 1);
            bool inside =
                (lba >= 100 && lba + count <= 200) || (count == 1 && (lba == 300 || lba == 1300));
            CHECK(nvme_gate_io(&g, w, 512, count * 512) == inside);
        }
    }
    uint8_t w[NVME_SQE] = {[0] = NVME_IO_WRITE};
    put32(w + 4, 1);
    put64(w + 40, UINT64_MAX); // first + count would wrap into a range
    put32(w + 48, 200);
    CHECK(!nvme_gate_io(&g, w, 512, 201 * 512));
    put64(w + 40, 100);
    put32(w + 48, 0);
    CHECK(nvme_gate_io(&g, w, 512, 512));
    CHECK(!nvme_gate_io(&g, w, 512, 1024)); // the count is not the data's
    // Each reserved or shaping field in turn: fused, SGL, metadata, the
    // namespace, and every high bit of the command's last words.
    static const unsigned field[] = {1, 4, 16, 50, 51, 52, 56, 60};
    for (unsigned i = 0; i < sizeof field / sizeof *field; i++) {
        uint8_t bad[NVME_SQE];
        memcpy(bad, w, sizeof bad);
        bad[field[i]] ^= 0x40;
        CHECK(!nvme_gate_io(&g, bad, 512, 512));
    }

    struct nvme_gate dry = g;
    dry.dry = true;
    CHECK(!nvme_gate_io(&dry, w, 512, 512));
    uint8_t flush[NVME_SQE] = {[0] = NVME_IO_FLUSH};
    put32(flush + 4, 1);
    CHECK(nvme_gate_io(&g, flush, 512, 0) && !nvme_gate_io(&dry, flush, 512, 0));
    struct nvme_gate none = {.nsid = 1};
    CHECK(!nvme_gate_io(&none, flush, 512, 0) && !nvme_gate_io(&none, w, 512, 512));

    // Through the controller: refused, and nothing reaches it.
    n.gate = g;
    memcpy(m.allow, g.range, sizeof g.range);
    m.allows = 3;
    const struct vx_segment one = {BASE + 16 * NVME_PAGE, 512};
    CHECK(nvme_submit(&n, 0, NVME_IO_WRITE, 99, &one, 1, 512) == NVME_DENIED);
    CHECK(!n.busy && !m.writes);
    CHECK(nvme_submit(&n, 0, NVME_IO_WRITE, 100, &one, 1, 512) == NVME_SENT && m.writes == 1);
}

// ---- bad devices ----

static void test_bad(void)
{
    struct nvme n;
    unsigned slot;
    uint16_t status;
    fresh(&n);
    CHECK(!nvme_bring_up(&n, 0x1b36, 8000));
    allow_all(&n);
    CHECK(nvme_reap(&n, &slot, &status) == NVME_NOTHING);
    m.held = true;
    CHECK(nvme_submit(&n, 2, NVME_IO_FLUSH, 0, nullptr, 0, 0) == NVME_SENT);
    CHECK(nvme_reap(&n, &slot, &status) == NVME_NOTHING);
    complete(m.icq, m.isize, &m.icq_tail, &m.iphase, 3, 1, 0); // an idle slot
    CHECK(nvme_reap(&n, &slot, &status) == NVME_BAD);
    complete(m.icq, m.isize, &m.icq_tail, &m.iphase, 2, 0, 0); // another queue's
    CHECK(nvme_reap(&n, &slot, &status) == NVME_BAD);
    complete(m.icq, m.isize, &m.icq_tail, &m.iphase, 500, 1, 0); // none
    CHECK(nvme_reap(&n, &slot, &status) == NVME_BAD);
    m.held = false;
    m.next_status = 0x281;
    run_io();
    CHECK(nvme_reap(&n, &slot, &status) == NVME_DONE && slot == 2 && status == 0x281);
    m.csts |= 2;
    CHECK(nvme_failed(&n) && !nvme_gone(&n));
    m.csts = UINT32_MAX;
    m.never_off = true;
    CHECK(nvme_gone(&n) && !nvme_disable(&n, 100));
}

// ---- choosing the ranges ----

#define BLOCKS 8192
#define ENTRIES 128

static uint8_t gpt_disk[BLOCKS * 4096];
static uint32_t bs;
static const uint8_t boot_guid[16] = {0xb0, 1, 2, 3};
static const uint8_t esp_type[16] = {0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11,
                                     0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b};
static const uint8_t record_type[16] = SLOT_PART_TYPE;
static const uint8_t other_type[16] = {0x11, 0x22};
static unsigned reads, change_at;

static bool gpt_read(void *, uint64_t block, uint32_t count, void *out)
{
    CHECK(block < BLOCKS && count <= BLOCKS - block);
    // A table that changes between the two readings.
    if (change_at && ++reads == change_at) {
        gpt_disk[(size_t)2 * bs + 56] ^= 1;
    }
    memcpy(out, gpt_disk + block * bs, (size_t)count * bs);
    return true;
}

static uint32_t table_blocks(void)
{
    return (ENTRIES * 128 + bs - 1) / bs;
}

static uint8_t *entry(unsigned copy, unsigned i)
{
    uint64_t table = copy ? BLOCKS - 1 - table_blocks() : 2;
    return gpt_disk + table * bs + (size_t)i * 128;
}

static void part(unsigned i, const uint8_t *type, const uint8_t *guid, uint64_t first,
                 uint64_t last)
{
    for (unsigned c = 0; c < 2; c++) {
        uint8_t *e = entry(c, i);
        memset(e, 0, 128);
        memcpy(e, type, 16);
        memcpy(e + 16, guid, 16);
        put64(e + 32, first);
        put64(e + 40, last);
    }
}

// The headers over whatever the arrays now hold.
static void seal(void)
{
    for (unsigned c = 0; c < 2; c++) {
        uint64_t here = c ? BLOCKS - 1 : 1;
        uint8_t *h = gpt_disk + here * bs;
        memset(h, 0, bs);
        memcpy(h, "EFI PART", 8);
        put32(h + 8, 0x10000);
        put32(h + 12, 92);
        put64(h + 24, here);
        put64(h + 32, c ? 1 : BLOCKS - 1);
        put64(h + 40, 2 + table_blocks());
        put64(h + 48, BLOCKS - 2 - table_blocks());
        h[56] = 0xd1;
        put64(h + 72, c ? BLOCKS - 1 - table_blocks() : 2);
        put32(h + 80, ENTRIES);
        put32(h + 84, 128);
        put32(h + 88, slot_crc32(entry(c, 0), ENTRIES * 128));
        put32(h + 16, slot_crc32(h, 92));
    }
}

static uint64_t record_blocks(void)
{
    return SLOT_PART_BYTES / bs;
}

// A boot partition, a foreign one and the record's.
static void make_disk(uint32_t block_size)
{
    bs = block_size;
    memset(gpt_disk, 0, sizeof gpt_disk);
    gpt_disk[510] = 0x55;
    gpt_disk[511] = 0xaa;
    gpt_disk[446 + 4] = 0xee;
    uint8_t g1[16] = {1}, g2[16] = {2};
    part(0, esp_type, boot_guid, 100, 199);
    part(1, other_type, g1, 200, 299);
    part(3, record_type, g2, 400, 400 + record_blocks() - 1);
    seal();
}

static const char *choose(struct nvme_gate *g)
{
    static uint8_t work[NVME_GATE_WORK];
    reads = 0;
    *g = (struct nvme_gate){.nsid = 1};
    return nvme_gate_choose(g, gpt_read, nullptr, bs, BLOCKS, boot_guid, work);
}

static void test_choose(uint32_t block_size)
{
    struct nvme_gate g;
    make_disk(block_size);
    CHECK(!choose(&g));
    CHECK(g.ranges == 3 && g.boot && g.range[0].first == 100 && g.range[0].last == 199);
    CHECK(g.range[1].first == 400 && g.range[1].last == 400);
    CHECK(g.range[2].first == 400 + record_blocks() / 2 && g.range[2].last == g.range[2].first);

#define REFUSED()                                                                                  \
    do {                                                                                           \
        CHECK(choose(&g));                                                                         \
        CHECK(!g.ranges);                                                                          \
    } while (0)
    make_disk(block_size);
    gpt_disk[510] = 0;
    REFUSED();
    make_disk(block_size);
    gpt_disk[446 + 4] = 0x83; // relabelled
    REFUSED();
    make_disk(block_size);
    gpt_disk[bs + 20] ^= 1; // the primary header
    REFUSED();
    make_disk(block_size);
    entry(0, 1)[32] ^= 1; // the primary array
    REFUSED();
    make_disk(block_size);
    gpt_disk[(size_t)(BLOCKS - 1) * bs + 20] ^= 1; // the backup header
    REFUSED();
    make_disk(block_size);
    entry(1, 1)[32] ^= 1;
    REFUSED();
    make_disk(block_size);
    entry(1, 1)[40] ^= 1; // both whole, and not the same
    seal();
    REFUSED();
    make_disk(block_size);
    change_at = 6; // the second reading's first array
    REFUSED();
    change_at = 0;
    make_disk(block_size);
    uint8_t g3[16] = {3};
    part(2, other_type, g3, 150, 160); // overlap
    seal();
    REFUSED();
    make_disk(block_size);
    part(2, other_type, g3, 1, 1); // outside the usable blocks
    seal();
    REFUSED();
    make_disk(block_size);
    part(2, esp_type, boot_guid, 300, 310);
    seal();
    REFUSED();
    make_disk(block_size);
    part(0, other_type, boot_guid, 100, 199);
    seal();
    REFUSED();
    make_disk(block_size);
    part(0, esp_type, g3, 100, 199); // not the boot disk
    seal();
    REFUSED();
    CHECK(!g.boot);
    make_disk(block_size);
    part(3, other_type, g3, 400, 400 + record_blocks() - 1); // no record partition
    seal();
    REFUSED();
    CHECK(g.boot && g.boot_range.first == 100); // still said, for a dry run
    make_disk(block_size);
    part(4, record_type, g3, 4000, 4000 + record_blocks() - 1);
    seal();
    REFUSED();
    make_disk(block_size);
    part(3, record_type, g3, 400, 400 + record_blocks() - 2); // too small
    seal();
    REFUSED();
    make_disk(block_size);
    const uint8_t zero[16] = {};
    static uint8_t work[NVME_GATE_WORK];
    CHECK(nvme_gate_choose(&g, gpt_read, nullptr, bs, BLOCKS, zero, work) && !g.ranges);
#undef REFUSED
}

// Bytes of the tables changed at random, sealed again or not: no range ever
// reaches a header, an array or another partition.
static void test_choose_fuzz(void)
{
    uint32_t state = 7;
    for (unsigned turn = 0; turn < 20000; turn++) {
        make_disk(512);
        for (unsigned k = 0; k <= turn % 4; k++) {
            state = state * 1103515245 + 12345;
            unsigned i = (state >> 8) % 6, field = (state >> 16) % 48;
            state = state * 1103515245 + 12345;
            uint8_t v = (uint8_t)(state >> 8);
            entry(0, i)[field] = v;
            entry(1, i)[field] = v;
        }
        if (turn % 5)
            seal();
        struct nvme_gate g;
        const char *why = choose(&g);
        if (why) {
            CHECK(!g.ranges);
            continue;
        }
        for (unsigned r = 0; r < g.ranges; r++) {
            CHECK(g.range[r].first >= 2 + table_blocks());
            CHECK(g.range[r].last <= BLOCKS - 2 - table_blocks());
            unsigned inside = 0;
            for (unsigned i = 0; i < ENTRIES; i++) {
                const uint8_t *e = entry(0, i);
                if (!memcmp(e, (const uint8_t[16]){}, 16))
                    continue;
                uint64_t first = get64(e + 32), last = get64(e + 40);
                if (g.range[r].first > last || g.range[r].last < first)
                    continue;
                // The one partition it lies in is wholly around it, and is the
                // boot partition or the record's.
                CHECK(first <= g.range[r].first && last >= g.range[r].last);
                CHECK(r ? !memcmp(e, record_type, 16) : !memcmp(e + 16, boot_guid, 16));
                inside++;
            }
            CHECK(inside == 1);
        }
        if (vx_test_failures)
            return;
    }
}

int main(void)
{
    test_bring_up();
    test_data(512);
    test_data(4096);
    test_gate_commands();
    test_bad();
    test_choose(512);
    test_choose(4096);
    test_choose_fuzz();
    return TEST_RESULT();
}
