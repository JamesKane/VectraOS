// SPDX-License-Identifier: BSD-2-Clause
#include <drvclass/queue.h>
#include <rt/string.h>

#define MINUTE UINT64_C(60000000000)
#define RESETS_MAX 3

void drvq_init(struct drvq *q, const struct drvq_ops *ops, unsigned depth, uint64_t allow_ns,
               uint64_t per_mib_ns)
{
    *q = (struct drvq){.ops = ops,
                       .allow_ns = allow_ns,
                       .per_mib_ns = per_mib_ns,
                       .depth = depth < DRVQ_SLOTS ? depth : DRVQ_SLOTS};
}

static bool submit(struct drvq *q, struct port_io *io)
{
    unsigned n = 0;
    while (n < q->depth && q->slot[n].io)
        n++;
    if (n == q->depth)
        return false;
    uint64_t outstanding = io->length;
    for (unsigned i = 0; i < q->depth; i++)
        outstanding += q->slot[i].io ? q->slot[i].io->length : 0;
    // Set first: a model may finish it inside submit.
    q->slot[n].io = io;
    q->slot[n].deadline =
        q->ops->now(q->ops->ctx) + q->allow_ns + (outstanding >> 20) * q->per_mib_ns;
    if (q->ops->submit(q->ops->ctx, n, io))
        return true;
    q->slot[n].io = nullptr;
    return false;
}

void drvq_give(struct drvq *q, struct port_io *io)
{
    if (q->waits || !submit(q, io))
        q->waiting[(q->first + q->waits++) % DRVQ_SLOTS] = io;
}

void drvq_feed(struct drvq *q)
{
    while (q->waits && submit(q, q->waiting[q->first])) {
        q->first = (q->first + 1) % DRVQ_SLOTS;
        q->waits--;
    }
}

struct port_io *drvq_take(struct drvq *q, unsigned n)
{
    if (n >= q->depth)
        return nullptr;
    struct port_io *io = q->slot[n].io;
    q->slot[n].io = nullptr;
    return io;
}

void drvq_cancel(struct drvq *q, unsigned client)
{
    unsigned waits = q->waits, kept = 0;
    struct port_io *left[DRVQ_SLOTS];
    for (unsigned i = 0; i < waits; i++) {
        struct port_io *io = q->waiting[(q->first + i) % DRVQ_SLOTS];
        if (io->client == client)
            q->ops->complete(q->ops->ctx, io, PORT_ERROR_ABORTED, 0);
        else
            left[kept++] = io;
    }
    memcpy(q->waiting, left, kept * sizeof left[0]);
    q->first = 0;
    q->waits = kept;
}

uint64_t drvq_deadline(const struct drvq *q)
{
    uint64_t first = 0;
    for (unsigned n = 0; n < q->depth; n++)
        if (q->slot[n].io && (!first || q->slot[n].deadline < first))
            first = q->slot[n].deadline;
    return first;
}

bool drvq_reset(struct drvq *q, int32_t why)
{
    uint64_t now = q->ops->now(q->ops->ctx);
    if (!q->resets || now - q->reset_since > MINUTE) {
        q->reset_since = now;
        q->resets = 0;
    }
    // A device that will not stop still has the buffers: only a reset of the
    // function, which is the device manager's, may take them back.
    if (++q->resets >= RESETS_MAX || !q->ops->stop(q->ops->ctx))
        return false;
    for (unsigned n = 0; n < q->depth; n++) {
        struct port_io *io = drvq_take(q, n);
        if (io)
            q->ops->complete(q->ops->ctx, io, why, 0);
    }
    if (!q->ops->start(q->ops->ctx))
        return false;
    drvq_feed(q);
    return true;
}

bool drvq_expire(struct drvq *q, bool *reset)
{
    uint64_t at = drvq_deadline(q);
    *reset = at && at <= q->ops->now(q->ops->ctx);
    return !*reset || drvq_reset(q, PORT_ERROR_TIMED_OUT);
}
