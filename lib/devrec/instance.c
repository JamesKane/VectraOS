// SPDX-License-Identifier: BSD-2-Clause
#include <devrec/instance.h>

// Whether what is attached may be let go of: the unit takes the mapping away
// itself; with none in front only a reset says the device holds no address.
static bool released(const struct devrec_instance *i, enum pci_stopped stopped)
{
    return i->confined || i->cannot_master || stopped == PCI_STOPPED_RESET ||
           (i->quiesced && stopped == PCI_STOPPED_QUIET);
}

static void end_stream(struct devrec_instance *i)
{
    i->effects->stream_end(i->effects->ctx);
    i->stream = false;
    i->frozen = false;
}

enum vx_status devrec_start(struct devrec_instance *i)
{
    const struct devrec_effects *e = i->effects;
    if (i->gone)
        return VX_REVOKED;
    if (i->made)
        return VX_BUSY;
    if (i->frozen) {
        if (!released(i, e->stop(e->ctx)))
            return VX_BUSY;
        end_stream(i);
    }
    // Before the lease and the vectors: a function reset clears the MSI-X table.
    if (i->stop_first) {
        i->stop_first = false;
        (void)e->stop(e->ctx);
    }
    i->made = true;
    i->quiesced = false;
    enum vx_status status = e->lease(e->ctx);
    if (status == VX_OK)
        status = e->windows(e->ctx);
    if (status == VX_OK) {
        status = e->stream(e->ctx, &i->confined);
        i->stream = status == VX_OK;
    }
    if (status == VX_OK)
        status = e->vectors(e->ctx);
    if (status == VX_OK)
        status = e->launch(e->ctx);
    if (status != VX_OK)
        devrec_end(i);
    return status;
}

void devrec_end(struct devrec_instance *i)
{
    const struct devrec_effects *e = i->effects;
    if (!i->made)
        return;
    i->made = false;
    // The driver can no longer reach the device before the device is touched,
    // and the device is stopped before its memory is let go.
    e->sever(e->ctx);
    // A device that is gone answers nothing, and is not asked.
    enum pci_stopped stopped = i->gone ? PCI_STOPPED_UNSURE : e->stop(e->ctx);
    if (!i->stream)
        return;
    if (released(i, stopped))
        end_stream(i);
    else
        i->frozen = true;
}

void devrec_remove(struct devrec_instance *i, bool cannot_master)
{
    i->gone = true;
    i->cannot_master = i->cannot_master || cannot_master;
    // An instance that is made is ended by devrec_end; this is what was kept.
    if (!i->made && i->stream && released(i, PCI_STOPPED_UNSURE))
        end_stream(i);
}
