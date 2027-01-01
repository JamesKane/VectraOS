// SPDX-License-Identifier: BSD-2-Clause
// Warm boot and the deadline (platform §4.2, §4.4). The next kernel, boot image
// and command line are written into files here, checked by the kernel while the
// system still runs, and started when every service has been stopped. A warm
// boot is unconfirmed: it is confirmed within the deadline, or the machine is
// reset, and the firmware boots what is committed.
#include <stdatomic.h>
#include "internal.h"
#include "nodefiles.h"
#include "warm.h"

#define DEADLINE (UINT64_C(120) * SUPER_SECOND) // platform §4.2, proposed
#define BUSY_WAIT (UINT64_C(5) * SUPER_SECOND)  // for streams on their way out
#define IMAGE_CAP (UINT64_C(128) << 20)         // of the launcher's budget; the ABI takes more

struct staged {
    const char *name;
    uint64_t cap;
    struct handle memory;
    uint8_t *at; // mapped, or null
    size_t length;
};

enum { KERNEL, IMAGE, LINE, STAGED };

static struct {
    struct staged file[STAGED];
    struct handle trap; // reset and warm boot
    struct vx_boot_facts facts;
    bool pending, confirmed;
    uint64_t deadline; // 0: none
    struct dispatch_timer timer;
} warm = {.file = {{.name = "kernel", .cap = VX_WARM_KERNEL_MAX},
                   {.name = "bootfs", .cap = IMAGE_CAP},
                   {.name = "cmdline", .cap = VX_WARM_LINE_MAX}}};

// ---- the files ----

static void discard(struct staged *s)
{
    if (s->at)
        (void)vx_unmap(vx_self(), (uintptr_t)s->at, (s->cap + PAGE - 1) / PAGE * PAGE);
    if (s->memory.value)
        vx_close(&s->memory);
    s->at = nullptr;
    s->length = 0;
}

static uint64_t staged_size(void *ctx)
{
    return ((const struct staged *)ctx)->length;
}

// Written from the start, and then only appended to: a write at 0 begins again.
static enum node_error staged_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                    uint32_t size, uint32_t *count)
{
    (void)open;
    struct staged *s = ctx;
    *count = 0;
    if (warm.pending)
        return NODE_ERROR_EXISTS;
    if (!offset)
        discard(s);
    else if (offset != s->length)
        return NODE_ERROR_INVALID;
    if (size > s->cap - s->length)
        return NODE_ERROR_NO_SPACE;
    if (!size)
        return NODE_OK;
    if (!s->at) {
        // Lazily: only the pages written are ever paid for.
        uint64_t pages = (s->cap + PAGE - 1) / PAGE, at = 0;
        if (vx_mem_create(pages, 0, 0, &s->memory) != VX_OK ||
            vx_map(vx_self(), s->memory, 0, pages * PAGE, 0, VX_MAP_READ | VX_MAP_WRITE, &at) !=
                VX_OK) {
            discard(s);
            return NODE_ERROR_NO_SPACE;
        }
        s->at = (uint8_t *)(uintptr_t)at;
    }
    memcpy(s->at + s->length, data, size);
    s->length += size;
    *count = size;
    return NODE_OK;
}

static const struct nodetree_file_ops staged_ops = {.size = staged_size, .write = staged_write};

// ---- the kernel's part ----

static enum vx_status call_kernel(uint64_t flags)
{
    struct vx_warm_boot req = {.kernel = (uintptr_t)warm.file[KERNEL].at,
                               .kernel_length = warm.file[KERNEL].length,
                               .image = (uintptr_t)warm.file[IMAGE].at,
                               .image_length = warm.file[IMAGE].length,
                               .command_line = (uintptr_t)warm.file[LINE].at,
                               .command_line_length = warm.file[LINE].length,
                               .flags = flags};
    size_t length = 0;
    const void *pack = node_files_pack(&length);
    req.node_files = (uintptr_t)pack;
    req.node_files_length = length;
    return vx_trap_call(warm.trap, VX_TRAP_WARM_BOOT, &req, sizeof req);
}

[[noreturn]] static void reset(const char *why)
{
    vx_print("launcher: %s: resetting", why);
    if (warm.trap.value)
        (void)vx_trap_call(warm.trap, VX_TRAP_RESET, nullptr, 0);
    vx_exits(2, "a reset is due");
}

enum node_error warm_stage(enum warm_file which, uint64_t offset, const uint8_t *data,
                           uint32_t size)
{
    uint32_t count;
    return staged_write(&warm.file[which], nullptr, offset, data, size, &count);
}

void warm_discard(enum warm_file which)
{
    if (!warm.pending)
        discard(&warm.file[which]);
}

unsigned warm_count(void)
{
    return warm.facts.warm_boots;
}

enum node_error warm_prepare(void)
{
    if (warm.pending || L.super.phase != SUPER_PHASE_RUN)
        return NODE_ERROR_EXISTS;
    if (!warm.trap.value)
        return NODE_ERROR_UNSUPPORTED;
    if (!warm.file[KERNEL].length || !warm.file[IMAGE].length)
        return NODE_ERROR_INVALID;
    // Loaded and checked while a refusal costs nothing.
    enum vx_status status = call_kernel(VX_WARM_CHECK);
    if (status != VX_OK) {
        vx_print("launcher: warm boot refused, status %u", status);
        return status == VX_UNSUPPORTED ? NODE_ERROR_UNSUPPORTED
               : status == VX_INVALID   ? NODE_ERROR_INVALID
                                        : NODE_ERROR_IO;
    }
    return NODE_OK;
}

void warm_go(void)
{
    if (warm.pending || L.super.phase != SUPER_PHASE_RUN)
        return;
    vx_print("launcher: warm boot: stopping the system");
    warm.pending = true;
    super_shutdown(&L.super, launcher_now());
    launcher_kick();
}

enum node_error launcher_warm_boot(void)
{
    enum node_error e = warm_prepare();
    if (e == NODE_OK)
        warm_go();
    return e;
}

void warm_shutdown_done(void)
{
    if (!warm.pending)
        return;
    uint64_t until = launcher_now() + BUSY_WAIT, bits;
    struct handle never = {}; // a signal nobody raises: to sleep on
    (void)vx_signal_create(&never);
    enum vx_status status;
    while ((status = call_kernel(0)) == VX_BUSY && launcher_now() < until)
        (void)vx_signal_wait(never, 1, launcher_now() + SUPER_SECOND / 20, 0, &bits);
    vx_print("launcher: the kernel did not warm boot, status %u", status);
    reset("the system is stopped");
}

// ---- the deadline ----

static void expired(struct dispatch_timer *t)
{
    (void)t;
    reset("not confirmed by the deadline");
}

static void arm(uint64_t deadline)
{
    warm.deadline = deadline;
    dispatch_timer_arm(&L.loop, &warm.timer, deadline, SUPER_SECOND / 10, expired);
}

void launcher_boot_confirmed(void)
{
    if (warm.deadline)
        vx_print("launcher: this boot is confirmed");
    warm.confirmed = true;
    warm.deadline = 0;
    dispatch_timer_cancel(&L.loop, &warm.timer);
}

void launcher_boot_committed(void)
{
    launcher_boot_confirmed();
    // The slot record says so: the kernel too, and a panic now is a confirmed
    // boot's (kernel §4.5). A confirm with no record behind it (a warm boot's,
    // or one written to the machine file) only ends the deadline.
    enum vx_status status = vx_boot_confirm();
    if (status != VX_OK)
        vx_print("launcher: the kernel was not told of the commit: %u", status);
}

bool launcher_confirmed(void)
{
    return warm.confirmed || !(warm.facts.trial || warm.facts.warm_boots);
}

uint64_t launcher_deadline_left(void)
{
    uint64_t now = launcher_now();
    return warm.deadline > now ? (warm.deadline - now) / SUPER_SECOND : 0;
}

void launcher_deadline_drop(void)
{
    if (warm.deadline)
        vx_print("launcher: a manual trial: no deadline");
    warm.deadline = 0;
    dispatch_timer_cancel(&L.loop, &warm.timer);
}

// "deadline N": sooner only, so that no writer can put the reset off.
static enum node_error shorten(const char *text, size_t n)
{
    uint64_t seconds = 0;
    if (!n || n > 6)
        return NODE_ERROR_INVALID;
    for (size_t i = 0; i < n; i++) {
        if (text[i] < '0' || text[i] > '9')
            return NODE_ERROR_INVALID;
        seconds = seconds * 10 + (uint64_t)(text[i] - '0');
    }
    uint64_t at = launcher_now() + seconds * SUPER_SECOND;
    if (!warm.deadline || at >= warm.deadline)
        return NODE_ERROR_DENIED;
    // Said before the clock runs: the reset may leave the writer no time to.
    vx_print("launcher: to be confirmed within %llu s", (unsigned long long)seconds);
    arm(at);
    return NODE_OK;
}

enum node_error warm_command(const char *text, size_t n)
{
    while (n && text[n - 1] == '\n')
        n--;
    if (n == 8 && !memcmp(text, "warmboot", 8))
        return launcher_warm_boot();
    if (n == 7 && !memcmp(text, "confirm", 7)) {
        launcher_boot_confirmed();
        return NODE_OK;
    }
    if (n > 9 && !memcmp(text, "deadline ", 9))
        return shorten(text + 9, n - 9);
    return NODE_ERROR_UNSUPPORTED;
}

static void status_text(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    uint64_t now = launcher_now();
    uint64_t left = warm.deadline > now ? (warm.deadline - now) / SUPER_SECOND : 0;
    nodetree_printf(out, "slot %c\ntrial %u\nwarm %u\nconfirmed %u\ndeadline %llu\n",
                    'a' + (int)warm.facts.slot, warm.facts.trial, warm.facts.warm_boots,
                    !warm.deadline || warm.confirmed ? 1u : 0u, (unsigned long long)left);
}

// ---- start ----

static void read_facts(void)
{
    struct handle facts = vx_startup_handle(VX_START_BOOT_FACTS);
    uint64_t at = 0;
    if (!facts.value || vx_map(vx_self(), facts, 0, PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        return;
    memcpy(&warm.facts, (const void *)(uintptr_t)at, sizeof warm.facts);
    (void)vx_unmap(vx_self(), at, PAGE);
}

void warm_setup(struct treenode *machine)
{
    read_facts();
    // The launcher's own trap: what is kept of the lease on all hardware.
    struct handle lease = {};
    uint64_t rsdp = 0;
    if (vx_lease_root(&lease, &rsdp) == VX_OK) {
        if (vx_trap_create(lease, UINT64_C(1) << VX_TRAP_RESET | UINT64_C(1) << VX_TRAP_WARM_BOOT,
                           &warm.trap) != VX_OK)
            warm.trap = (struct handle){};
        vx_close(&lease);
    }
    struct treenode *dir = nodetree_add_dir(machine, "warm");
    for (unsigned i = 0; dir && i < STAGED; i++) {
        struct treenode *file =
            nodetree_add_file(dir, warm.file[i].name, &staged_ops, &warm.file[i]);
        if (file)
            nodetree_set_rights(file, NODE_RIGHTS_WRITE);
    }
    nodetree_add_text(machine, "status", status_text, nullptr, nullptr);
    if (warm.facts.trial || warm.facts.warm_boots) {
        vx_print("launcher: unconfirmed boot: %llu s to be confirmed",
                 (unsigned long long)(DEADLINE / SUPER_SECOND));
        arm(launcher_now() + DEADLINE);
    }
}
