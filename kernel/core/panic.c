// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/heartbeat.h>
#include <kbase/klogring.h>
#include <kbase/panicrec.h>
#include <kbase/quiesce.h>
#include <kbase/sched.h>
#include <kbase/trace.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <kernel/panic.h>
#include <rt/inttypes.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <stdatomic.h>

#define TAIL 16
#define FRAMES 32

extern const char __image_start[];

static struct panic_header *record; // the reserved range, or null
static uint64_t image;
// `reset`: always. `reset_unconfirmed`: until the boot is committed.
static bool reset, reset_unconfirmed;
static char message[512];
static size_t length;
static _Atomic unsigned owner; // the panicking core + 1
// Set in it by a warm boot, in the one store that takes the machine: the jump is
// under way, and any core\'s panic resets.
#define WARMING (1u << 31)
// Not on the stack, which may be what failed.
static struct vx_log_record logs[TAIL];
static struct trace_record traces[TAIL * 4];
static uint64_t frames[FRAMES];

uint64_t panic_range(const struct bootinfo *info)
{
    return info->kernel_region + KERNEL_REGION_PANIC;
}

void panic_write(const char *text, size_t n)
{
    machine_console_write(text, n);
    // The record keeps the message without the word the harness looks for.
    if (!length && n == 7 && !memcmp(text, "panic: ", 7))
        return;
    for (size_t i = 0; i < n && length < sizeof message; i++)
        message[length++] = text[i];
}

// Return addresses along the frame pointers, within one stack.
static size_t backtrace(const uint64_t *frame)
{
    size_t n = 0;
    uintptr_t low = (uintptr_t)frame;
    while (n < FRAMES && frame && !((uintptr_t)frame % 8) && (uintptr_t)frame >= low &&
           (uintptr_t)frame - low < 16384 && (uintptr_t)frame >> 63) {
        frames[n++] = frame[1];
        const uint64_t *next = (const uint64_t *)frame[0];
        if (next <= frame)
            break;
        frame = next;
    }
    return n;
}

static void write_record(void)
{
    if (!record)
        return;
    struct panic_writer w;
    panicrec_begin(&w, record, KERNEL_REGION_PANIC_SIZE);
    panicrec_section(&w, PANIC_MESSAGE, message, length);
    const uint64_t *frame = __builtin_frame_address(0);
    uint64_t registers[] = {(uintptr_t)__builtin_return_address(0), (uintptr_t)&w,
                            (uintptr_t)frame};
    panicrec_section(&w, PANIC_REGISTERS, registers, sizeof registers);
    panicrec_section(&w, PANIC_BACKTRACE, frames, backtrace(frame) * sizeof frames[0]);
    panicrec_section(&w, PANIC_LOG, logs, log_tail(logs, TAIL) * sizeof logs[0]);
    panicrec_section(&w, PANIC_TRACE, traces,
                     trace_read(machine_core(), traces, TAIL * 4) * sizeof traces[0]);
    static uint64_t sequence;
    panicrec_end(&w, &(struct panic_header){.sequence = sequence + 1,
                                            .core = machine_core(),
                                            .time_ns = machine_now(),
                                            .image = image,
                                            .link_base = (uintptr_t)__image_start});
    machine_clean(record, w.used);
}

static void replay(void)
{
    uint32_t sets = quiesce_replay();
    char said[] = "vectra: quiesce: 000 sets\n";
    said[17] = (char)('0' + sets / 100 % 10);
    said[18] = (char)('0' + sets / 10 % 10);
    said[19] = (char)('0' + sets % 10);
    machine_console_write(said, sizeof said - 1);
}

void panic_halt(void)
{
    unsigned none = 0, me = machine_core() + 1;
    if (!atomic_compare_exchange_strong(&owner, &none, me)) {
        if (none & WARMING)
            machine_reset(); // the core that owns it may wait on this one
        if (none != me)
            machine_halt_in_panic(); // another core is writing
        // A fault while writing the record: give it up.
    } else {
        machine_stop_others();
        write_record();
        // After the record, which a device that hangs the bus must not lose.
        replay();
    }
    if (reset || (reset_unconfirmed && !boot_confirmed()))
        machine_reset();
    machine_halt();
}

uint32_t machine_trap_functions(void)
{
    return 1u << VX_TRAP_RESET | (machine_can_off() ? 1u << VX_TRAP_POWER_OFF : 0) |
           1u << VX_TRAP_WARM_BOOT;
}

// An orderly end: devices stopped as at a panic, with no record.
void machine_power_down(bool off)
{
    // One core ends the machine; a panic elsewhere halts, and this one too if
    // a panic got there first.
    unsigned none = 0;
    if (!atomic_compare_exchange_strong(&owner, &none, machine_core() + 1))
        machine_halt();
    machine_stop_others();
    replay();
    if (off)
        machine_off();
    machine_reset();
}

void panic_resets(void)
{
    reset_unconfirmed = true;
}

void panic_warm(const struct warm_jump *j)
{
    // A panic that got there first has the machine.
    unsigned none = 0;
    if (!atomic_compare_exchange_strong(&owner, &none, (machine_core() + 1) | WARMING))
        machine_halt();
    reset = true;
    machine_warm_stop();
    replay();
    if (!machine_iommu_stop()) {
        static const char said[] = "vectra: warm boot: an IOMMU did not stop; resetting\n";
        machine_console_write(said, sizeof said - 1);
        machine_reset();
    }
    machine_warm_jump(j);
}

static void show(void)
{
    const uint8_t *base = (const uint8_t *)record;
    struct panic_section s;
    size_t at = 0;
    for (const void *data; (data = panicrec_next(base, &at, &s));) {
        if (s.tag == PANIC_MESSAGE) {
            klog("vectra: the last boot died on core %u: %.*s", record->core, (int)s.length,
                 (const char *)data);
        } else if (s.tag == PANIC_BACKTRACE) {
            for (size_t i = 0; i < s.length / 8; i++) {
                uint64_t a;
                memcpy(&a, (const uint8_t *)data + 8 * i, 8);
                klog("vectra: record: called from %" VX_PRIx64 "\n", a);
            }
        } else if (s.tag == PANIC_TRACE) {
            klog("vectra: record: %zu trace events\n", (size_t)s.length / sizeof traces[0]);
        } else if (s.tag == PANIC_LOG) {
            for (size_t i = 0; i < s.length / sizeof(struct vx_log_record); i++) {
                struct vx_log_record r;
                memcpy(&r, (const uint8_t *)data + i * sizeof r, sizeof r);
                size_t n = r.length < sizeof r.text ? r.length : sizeof r.text;
                // Indented: the harness counts check lines at a line's start.
                klog("vectra: record: log: %.*s\n", (int)n, r.text);
            }
        }
    }
}

bool panic_init(const struct bootinfo *info, bool resets)
{
    reset = resets;
    record = machine_phys(panic_range(info));
    image = info->kernel_region + KERNEL_REGION_IMAGE;
    if (!panicrec_valid(record, KERNEL_REGION_PANIC_SIZE) || record->state != PANIC_FRESH)
        return false;
    show();
    record->state = PANIC_SHOWN;
    machine_clean(record, sizeof *record);
    return true;
}
