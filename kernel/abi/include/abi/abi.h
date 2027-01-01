// SPDX-License-Identifier: BSD-2-Clause
// What crosses the kernel boundary: numbers, rights and layouts (M01-1). This
// is all that kernel and programs share. Its interface hash is the ABI stamp.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define VX_PAGE_SIZE 4096u
#define VX_PAGE_SHIFT 12

typedef uint64_t vx_handle;

enum vx_status : uint32_t {
#define VX_STATUS(number, name) VX_##name = number,
#include <abi/abi.def>
#undef VX_STATUS
};

enum vx_kind : uint16_t {
    VX_KIND_NONE = 0,
#define VX_KIND(number, name) VX_KIND_##name = number,
#include <abi/abi.def>
#undef VX_KIND
    VX_KIND_COUNT,
};

enum vx_op : uint32_t {
#define VX_OP(number, name, milestone, a0, a1, a2) VX_OP_##name = number,
#include <abi/abi.def>
#undef VX_OP
    VX_OP_END,
};

// Rights. The low five are common; a kind's own start at bit 8.
#define VX_R_GRANT (1u << 0)
#define VX_R_DESTROY (1u << 1)
#define VX_R_INSPECT (1u << 2)
#define VX_R_DEBUG (1u << 3)
#define VX_R_MANAGE (1u << 4)
#define VX_R_DOMAIN_KILL (1u << 8)
#define VX_R_DOMAIN_MAP (1u << 9)
#define VX_R_DOMAIN_SPAWN (1u << 10)
#define VX_R_THREAD_START (1u << 8)
#define VX_R_SCHED_BIND (1u << 8)
#define VX_R_MEMORY_MAP_READ (1u << 8)
#define VX_R_MEMORY_MAP_WRITE (1u << 9)
#define VX_R_MEMORY_MAP_EXEC (1u << 10)
#define VX_R_MEMORY_RESIZE (1u << 11)
#define VX_R_ENDPOINT_CALL (1u << 8)
#define VX_R_ENDPOINT_REPLY (1u << 9)
#define VX_R_BADGE_CALL (1u << 8)
#define VX_R_COUNTER_SIGNAL (1u << 8)
#define VX_R_COUNTER_WAIT (1u << 9)
#define VX_R_SIGNAL_RAISE (1u << 8)
#define VX_R_SIGNAL_WAIT (1u << 9)
#define VX_R_WAITSET_WAIT (1u << 8)
#define VX_R_DOORBELL_RING (1u << 8)
#define VX_R_WINDOW_MAP_READ (1u << 8)
#define VX_R_WINDOW_MAP_WRITE (1u << 9)
#define VX_R_TRAP_INVOKE (1u << 8)

// Domain authorities.
#define VX_AUTH_LOG 1u
#define VX_AUTH_MINT_EXEC 2u
#define VX_AUTH_HARDWARE 4u
#define VX_AUTH_HEARTBEAT 8u // the launcher's alone: no manifest names it
// The warm boot trap function needs it as well as the trap: a holder of the root
// lease can make the trap, and only the launcher is given this.
#define VX_AUTH_WARM_BOOT 16u
#define VX_AUTH_ALL 31u

// heartbeat's flag, with the same authority (kernel §4.5): the boot is committed.
// From then a panic and the watchdog treat it as a confirmed boot. One way.
#define VX_HEARTBEAT_CONFIRM 1u

// mem_create flags.
#define VX_MEM_EAGER 1u
#define VX_MEM_EXEC 2u
#define VX_MEM_RESIZABLE 4u
#define VX_MEM_PAGED 8u
#define VX_MEM_CONTIGUOUS 16u
#define VX_MEM_UNCACHED 32u

// map and protect access.
#define VX_MAP_READ 1u
#define VX_MAP_WRITE 2u
#define VX_MAP_EXEC 4u

enum vx_sched_kind : uint32_t {
    VX_SCHED_TIMESHARE = 1,
    VX_SCHED_FIXED = 2,
};

enum vx_thread_state : uint32_t {
    VX_THREAD_CREATED,
    VX_THREAD_READY,
    VX_THREAD_RUNNING,
    VX_THREAD_BLOCKED,
    VX_THREAD_THROTTLED,
    VX_THREAD_EXITED,
};

enum vx_cause : uint32_t {
    VX_CAUSE_LIVE,
    VX_CAUSE_EXIT,
    VX_CAUSE_FAULT,
    VX_CAUSE_KILLED,
};

// End codes the kernel gives.
#define VX_END_FAULT (UINT64_C(0xFA17) << 48)
#define VX_END_ABANDONED (UINT64_C(0xDEAD) << 48)

// Messages.
#define VX_MSG_WORDS 32
#define VX_MSG_HANDLES 3

struct vx_msg {
    uint64_t tag;
    uint32_t words;
    uint32_t handles; // the last `handles` of `words` are handles
    uint64_t word[VX_MSG_WORDS];
};
static_assert(sizeof(struct vx_msg) == 272);

#define VX_RECEIVED_KERNEL 1u
#define VX_RECEIVED_HANDLES_LOST 2u
#define VX_RECEIVED_BADGE 4u

struct vx_received {
    uint64_t flags;
    uint64_t cookie;
    uint64_t token;
    uint64_t reserved;
    struct vx_msg msg;
};
static_assert(sizeof(struct vx_received) == 304);

// A counter's status, set once, and its page (counter_page).
enum vx_counter_status : uint64_t {
    VX_COUNTER_NONE,
    VX_COUNTER_OK,
    VX_COUNTER_ERROR,
    VX_COUNTER_GONE,
};

struct vx_counter_page {
    uint64_t value, status;
};
static_assert(sizeof(struct vx_counter_page) == 16);

struct vx_event {
    uint64_t cookie, bits, kind, reserved;
};
static_assert(sizeof(struct vx_event) == 32);
#define VX_EVENT_GONE (UINT64_C(1) << 32)

enum vx_tag : uint64_t {
    VX_TAG_FAULT,
    VX_TAG_BADGE_GONE,
    VX_TAG_PAGE_WANTED,
    VX_TAG_CALL_GONE,
    VX_TAG_DOMAIN_GONE,
};

// A page-wanted message's words are the thread id, the page, a count and these
// flags. The reply's tag is the verdict: 0 retry, 1 fail.
#define VX_PAGE_WANTED_WRITE 1u

enum vx_fault_kind : uint32_t {
    VX_FAULT_UNMAPPED = 1,
    VX_FAULT_PERMISSION = 2,
    VX_FAULT_BUS = 3,
    VX_FAULT_PAGER = 4,
    VX_FAULT_NO_MEMORY = 7,
};

enum vx_verdict : uint64_t {
    VX_VERDICT_RETRY,
    VX_VERDICT_RESUME,
    VX_VERDICT_END_THREAD,
    VX_VERDICT_END_DOMAIN,
};

// Hardware (M4).
struct vx_range {
    uint64_t base, length;
};

struct vx_ports {
    uint16_t base, count;
    uint32_t reserved;
};

struct vx_dma_identity {
    uint32_t type; // 1 PCI requester, 2 IORT named component, 3 platform-record name
    uint32_t requester;
    char name[56];
};
static_assert(sizeof(struct vx_dma_identity) == 64);

#define VX_LEASE_LIST_MAX 64
#define VX_LEASE_PRESSURE 1u
#define VX_LEASE_TRACE 2u

// line_wired's flags.
#define VX_LINE_LEVEL 1u
#define VX_LINE_ACTIVE_LOW 2u
#define VX_LINE_SHARED 4u

struct vx_lease_spec {
    uint64_t mmio, ports, lines, identities;
    uint32_t mmio_count, port_count, line_count, identity_count;
    uint32_t vectors, traps;
    uint32_t flags, reserved;
};
static_assert(sizeof(struct vx_lease_spec) == 64);

struct vx_vector {
    uint64_t address;
    uint32_t data, core;
};

struct vx_line_info {
    uint32_t kind, count, number_or_flags, reserved;
    uint32_t core[32];
};
static_assert(sizeof(struct vx_line_info) == 144);

struct vx_segment {
    uint64_t address, length;
};

struct vx_stream_fault {
    uint64_t address;
    uint32_t direction, kind;
    uint64_t count;
};
static_assert(sizeof(struct vx_stream_fault) == 24);

struct vx_fb_info {
    uint64_t base, size;
    uint32_t width, height, stride, format;
};
static_assert(sizeof(struct vx_fb_info) == 32);

struct vx_quiesce_op {
    uint32_t kind, width;
    uint64_t offset, value, mask;
};
static_assert(sizeof(struct vx_quiesce_op) == 32);
#define VX_QUIESCE_OPS_MAX 8

enum vx_trap_function : uint32_t {
    VX_TRAP_PROBE = 1,
    VX_TRAP_RESET,
    VX_TRAP_POWER_OFF,
    VX_TRAP_WARM_BOOT,
    VX_TRAP_SAMPLER,
    VX_TRAP_SET_UTC,
    VX_TRAP_SET_CAPACITY,
};

// The warm boot trap function's argument: a kernel (a static PIE), a boot image,
// a command line (length 0 keeps the running one) and a pack of node files
// (length 0 for none), each in the caller's memory. On success the call does not
// return.
#define VX_WARM_CHECK 1u // load and check only, and change nothing
#define VX_WARM_KERNEL_MAX (UINT64_C(64) << 20)
#define VX_WARM_IMAGE_MAX (UINT64_C(1) << 30)
#define VX_WARM_NODE_MAX (UINT64_C(1) << 20)
#define VX_WARM_LINE_MAX 3839u
struct vx_warm_boot {
    uint64_t kernel, kernel_length, image, image_length, command_line, command_line_length,
        node_files, node_files_length, flags;
};

struct vx_utc {
    uint64_t seconds, counter;
};

struct vx_capacity {
    uint32_t core, capacity;
};

// Debugger registers.
struct vx_regs_arm64 {
    uint64_t x[31], sp, pc, pstate, tpidr;
};
static_assert(sizeof(struct vx_regs_arm64) == 280);

struct vx_regs_amd64 {
    uint64_t rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, r8_to_r15[8], rip, rflags, fs_base, gs_base;
};
static_assert(sizeof(struct vx_regs_amd64) == 160);

// What userboot is given (M01-1 §3.6).
struct vx_boot_facts {
    uint32_t slot, trial, warm_boots, console_kind;
    uint64_t console_base;
    uint8_t boot_partition[16];
    uint32_t watchdog, reserved; // 1: there is a hardware watchdog (platform §4.2)
};
static_assert(sizeof(struct vx_boot_facts) == 48);

struct vx_start {
    uint64_t self_domain;
    uint64_t boot_image;
    uint64_t log;
    uint64_t command_line;
    uint64_t node_files;
    uint64_t boot_facts;
    uint64_t panic_record;
};
static_assert(sizeof(struct vx_start) == 56);

// The support page (kernel §3.9).
#define VX_SUPPORT_PAGE UINT64_C(0x7FFFFFC000)

struct vx_support_core {
    uint64_t sequence, busy_ns, since, running;
};

struct vx_support {
    uint64_t abi_stamp, cores;
    uint64_t counter_hz, counter_kind;
    uint64_t utc_seconds, utc_counter, utc_lock;
    uint64_t reserved7;
    uint64_t frames_total, frames_free, frames_time;
    uint64_t idle_wakeups; // times any core left idle, since boot
    uint64_t reserved12[4];
    struct vx_support_core core[];
};
static_assert(sizeof(struct vx_support) == 128);

#define VX_USER_LOW UINT64_C(0x200000)
#define VX_USER_HIGH UINT64_C(0x7F00000000)

#define VX_LOG_TEXT 160

// The log (kernel §3.8): an OVERWRITE ring (§3.11, lib/ring) in the Memory the
// first program is given, VX_LOG_SLOTS slots of VX_LOG_SLOT_SIZE bytes. A slot
// is its sequence and one of these.
#define VX_LOG_FORMAT UINT64_C(0x4C4F4701)
#define VX_LOG_SLOTS 512
#define VX_LOG_SLOT_SIZE 192
struct vx_log_record {
    uint64_t time; // nanoseconds on the counter clock
    uint16_t core;
    uint8_t severity, length; // of text
    uint32_t domain;
    char text[VX_LOG_TEXT];
    uint64_t reserved; // a reader's copy is the whole slot after the sequence
};
static_assert(sizeof(struct vx_log_record) == VX_LOG_SLOT_SIZE - 8);
#define VX_RANDOM_MAX 256
#define VX_EVENTS_MAX 8
#define VX_PAGES_PER_CALL 512

// Fixed limits (M01-1 §6).
#define VX_HANDLES_MAX 15456
#define VX_DOMAIN_DEPTH_MAX 32
#define VX_MAPPINGS_MAX 8192
#define VX_CORES_MAX 256
#define VX_PRIORITIES 256
