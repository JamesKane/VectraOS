// SPDX-License-Identifier: BSD-2-Clause
// Notes (system §7.2): the queue is in the status page, and the launching side
// raises VX_NOTE_SIGNAL on VX_START_NOTES after adding to it.
#include <stdatomic.h>
#include "internal.h"

static void (*handler)(const char *note);
static struct vx_thread thread;

static int deliver(void *arg)
{
    struct vx_status_page *page = arg;
    struct handle signal = vx_startup_handle(VX_START_NOTES);
    uint64_t bits;
    while (vx_signal_wait(signal, VX_NOTE_SIGNAL, 0, 0, &bits) == VX_OK) {
        for (;;) {
            uint32_t tail = __atomic_load_n(&page->note_tail, __ATOMIC_RELAXED);
            if (tail == __atomic_load_n(&page->note_head, __ATOMIC_ACQUIRE))
                break;
            char note[VX_NOTE_MAX + 1];
            for (uint32_t i = 0; i < VX_NOTE_MAX; i++)
                note[i] = page->note[tail % VX_NOTES][i];
            note[VX_NOTE_MAX] = '\0';
            __atomic_store_n(&page->note_tail, tail + 1, __ATOMIC_RELEASE);
            handler(note);
        }
    }
    return 0;
}

enum vx_status vx_notify(void (*fn)(const char *note))
{
    struct vx_status_page *page = urt_status_page();
    if (!page || !vx_startup_handle(VX_START_NOTES).value)
        return VX_UNSUPPORTED;
    if (handler)
        return VX_BUSY;
    handler = fn;
    enum vx_status status = vx_thread_spawn(&thread, deliver, page, nullptr);
    if (status != VX_OK) {
        handler = nullptr;
        return status;
    }
    __atomic_fetch_or(&page->note_flags, VX_NOTES_HANDLED, __ATOMIC_SEQ_CST);
    return VX_OK;
}
