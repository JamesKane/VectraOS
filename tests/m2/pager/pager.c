// SPDX-License-Identifier: BSD-2-Clause
// A test pager (M2 exit criteria): a thread of this program serves a paged
// memory, which it and its children fault on. It supplies, tracks dirty pages,
// evicts and fails; a child's end shows what a failed page and a dead pager do.
// Exits 0 if all is well.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define CHILD_MEMORY ((enum vx_startup_type)100)
#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define PAGES 64
#define COOKIE 0x9A6E
#define RW (VX_MAP_READ | VX_MAP_WRITE)

// What the pager does with a request for a page.
enum answer {
    SUPPLY, // the default
    FAIL,
    SIT,  // keeps the token: the child is killed while it waits
    QUIT, // drops the token and the endpoint: the pager is gone
};

#define FAIL_PAGE 20
#define SIT_PAGE 21
#define QUIT_PAGE 22
#define CHILD_AT UINT64_C(0x10000000) // where a child maps the memory

static _Atomic uint32_t failures, requests, gone_notices, sat;
static struct handle endpoint, memory, source;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("pager-test: line %d failed", __LINE__);                                      \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static int serve(void *unused)
{
    (void)unused;
    VX_INCOMING(in);
    struct reply_token held = {};
    for (;;) {
        enum vx_status status = vx_recv(endpoint, &in, 0, 0);
        if (status != VX_OK) {
            EXPECT(status == VX_REVOKED);
            break;
        }
        if (in.msg.tag == VX_TAG_CALL_GONE) {
            gone_notices++;
            if (held.value)
                vx_token_drop(&held);
            continue;
        }
        EXPECT(in.msg.tag == VX_TAG_PAGE_WANTED && in.cookie == COOKIE && in.msg.words == 4);
        uint64_t page = in.msg.word[1];
        requests++;
        enum answer answer = page == FAIL_PAGE   ? FAIL
                             : page == SIT_PAGE  ? SIT
                             : page == QUIT_PAGE ? QUIT
                                                 : SUPPLY;
        struct vx_msg verdict = {.tag = answer == FAIL};
        if (answer == SIT) {
            held = vx_token_keep(&in.token);
            sat = 1;
            continue;
        }
        if (answer == QUIT) {
            EXPECT(vx_close(&endpoint) == VX_OK);
            vx_token_drop(&in.token); // as a pager's death does, with the rest
            break;
        }
        if (answer == SUPPLY) {
            uint64_t filled = 0;
            EXPECT(vx_mem_supply(memory, page * PAGE, source, page * PAGE, 1, &filled) == VX_OK);
        }
        const struct vx_msg wrong = {.tag = 2};
        EXPECT(vx_reply(&in.token, &wrong) == VX_INVALID && in.token.value);
        EXPECT(vx_reply(&in.token, &verdict) == VX_OK);
    }
    return 0;
}

static volatile uint64_t *word_of(uint64_t base, uint64_t page)
{
    return (volatile uint64_t *)(uintptr_t)(base + page * PAGE);
}

static uint64_t dirty_bits(uint64_t page, uint64_t pages)
{
    uint64_t bits = 0, looked = 0;
    EXPECT(vx_mem_dirty(memory, page * PAGE, pages, &bits, &looked) == VX_OK && looked == pages);
    return bits;
}

// ---- in this domain ----

static void check_here(uint64_t at)
{
    for (uint64_t i = 0; i < 8; i++)
        EXPECT(*word_of(at, i) == 1000 + i);
    EXPECT(requests == 8 && dirty_bits(0, 8) == 0);
    *word_of(at, 2) = 2;
    *word_of(at, 5) = 5;
    EXPECT(dirty_bits(0, 8) == (1u << 2 | 1u << 5));
    EXPECT(dirty_bits(0, 8) == 0);
    *word_of(at, 5) = 55; // protected again, so seen again
    uint64_t dropped = 0;
    EXPECT(vx_mem_evict(memory, 0, 8, &dropped) == VX_OK && dropped == 7); // 5 is dirty
    EXPECT(*word_of(at, 5) == 55 && requests == 8);
    EXPECT(*word_of(at, 3) == 1003 && requests == 9);
    EXPECT(dirty_bits(0, 8) == 1u << 5);
    EXPECT(vx_mem_evict(memory, 0, 8, &dropped) == VX_OK && dropped == 2);

    // The kernel's own reads and writes wait for the pager too.
    EXPECT(vx_mem_dirty(memory, 0, 8, (uint64_t *)word_of(at, 12), nullptr) == VX_OK);
    EXPECT(requests == 10 && *word_of(at, 12) == 0);
    struct handle e = {}, pending = {};
    EXPECT(vx_endpoint_create(&e) == VX_OK);
    const struct vx_msg hello = {.words = 1, .word = {42}};
    EXPECT(vx_call_start(e, &hello, 0, &pending) == VX_OK);
    struct vx_incoming *out = (struct vx_incoming *)(uintptr_t)(at + 13 * PAGE);
    EXPECT(vx_recv(e, out, 0, 0) == VX_OK);
    EXPECT(requests == 11 && out->msg.word[0] == 42);
    struct reply_token token = vx_token_keep(&out->token);
    EXPECT(vx_reply(&token, &hello) == VX_OK);
    vx_close(&pending);
    vx_close(&e);
}

// ---- in children ----

static const void *self_elf;
static size_t self_size;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT(vx_info(image, &info) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), image, 0, info.a * PAGE, 0, VX_MAP_READ, &at) == VX_OK);
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)(uintptr_t)at, info.a * PAGE, "pager-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

static int touch(void *at)
{
    return (int)*(volatile uint64_t *)at;
}

// A child is told its page by its name. "page-NN" just reads it, and its domain
// ends if that faults. "kind-NN" takes the fault at an endpoint of its own, to
// see that it is the pager's, and exits 0 if so.
static int child(const char *name)
{
    uint64_t page = (uint64_t)(name[5] - '0') * 10 + (uint64_t)(name[6] - '0');
    uint64_t at = 0;
    if (vx_map(vx_self(), vx_startup_handle(CHILD_MEMORY), 0, PAGES * PAGE, CHILD_AT, VX_MAP_READ,
               &at) != VX_OK)
        return 2;
    if (name[0] == 'p')
        return *word_of(at, page) == 1000 + page ? 0 : 1;
    struct handle e = {};
    struct vx_thread thread;
    if (vx_endpoint_create(&e) != VX_OK || vx_fault_bind(vx_self(), e, 1) != VX_OK ||
        vx_thread_spawn(&thread, touch, (void *)(uintptr_t)(at + page * PAGE), nullptr) != VX_OK)
        return 3;
    VX_INCOMING(in);
    if (vx_recv(e, &in, 0, 0) != VX_OK)
        return 4;
    bool right = in.msg.tag == VX_TAG_FAULT && in.msg.word[1] == VX_FAULT_PAGER &&
                 in.msg.word[2] == at + page * PAGE;
    vx_domain_exit(right ? 0 : 5); // the faulter is never answered
}

static struct handle start_child(const char *kind, uint64_t page)
{
    char name[] = "page-00";
    memcpy(name, kind, 4);
    name[5] = (char)('0' + page / 10);
    name[6] = (char)('0' + page % 10);
    const struct vx_grant_spec grant = {CHILD_MEMORY, memory,
                                        VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = name,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 32,
                                       .budget_pages = 512,
                                       .grants = &grant,
                                       .grant_count = 1};
    struct handle domain = {};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    if (status != VX_OK)
        vx_print("pager-test: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    return domain;
}

static void ends(struct handle domain, uint32_t cause, uint64_t code)
{
    struct vx_domain_status s = {};
    EXPECT(vx_wait_dead(domain, 0, &s) == VX_OK);
    if (s.cause != cause || s.code != code)
        vx_print("pager-test: child ended with cause %u, code %llx", s.cause,
                 (unsigned long long)s.code);
    EXPECT(s.cause == cause && s.code == code);
    vx_close(&domain);
}

// The end of a child that faulted with nobody to tell: its code has the address.
static void faults(uint64_t page)
{
    ends(start_child("page", page), VX_CAUSE_FAULT, VX_END_FAULT | (CHILD_AT + page * PAGE));
}

static void reads(uint64_t page)
{
    ends(start_child("page", page), VX_CAUSE_EXIT, 0);
}

static void sees_pager_fault(uint64_t page)
{
    ends(start_child("kind", page), VX_CAUSE_EXIT, 0);
}

static void check_children(void)
{
    reads(30); // supplied
    faults(FAIL_PAGE);
    uint32_t before = requests;
    sees_pager_fault(FAIL_PAGE); // it stays failed
    EXPECT(requests == before);
    EXPECT(vx_mem_fail(memory, 40 * PAGE, 1) == VX_OK);
    sees_pager_fault(40);
    EXPECT(requests == before);

    struct handle waiting = start_child("page", SIT_PAGE);
    while (!sat)
        vx_yield();
    EXPECT(vx_domain_kill(waiting, 1) == VX_OK);
    ends(waiting, VX_CAUSE_KILLED, 1);
    while (!gone_notices)
        vx_yield();

    // The pager goes while a child waits for it, and later holes fail at once.
    faults(QUIT_PAGE);
    faults(50);
    sees_pager_fault(51);
    reads(30); // what was supplied is still there
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && (!memcmp(name, "page-", 5) || !memcmp(name, "kind-", 5)))
        return child(name);
    find_self();
    EXPECT(vx_endpoint_create(&endpoint) == VX_OK);
    EXPECT(vx_mem_create_from(endpoint, COOKIE, PAGES, VX_MEM_PAGED, 0, &memory) == VX_OK);
    EXPECT(vx_mem_create(PAGES, 0, 0, &source) == VX_OK);
    uint64_t from = 0, at = 0;
    EXPECT(vx_map(vx_self(), source, 0, PAGES * PAGE, 0, RW, &from) == VX_OK);
    for (uint64_t i = 0; i < PAGES; i++)
        *word_of(from, i) = 1000 + i;
    EXPECT(vx_map(vx_self(), memory, 0, PAGES * PAGE, 0, RW, &at) == VX_OK);
    if (failures)
        return 1;
    struct vx_thread pager;
    EXPECT(vx_thread_spawn(&pager, serve, nullptr, nullptr) == VX_OK);
    check_here(at);
    check_children();
    EXPECT(vx_thread_join(&pager) == 0);
    return failures ? 1 : 0;
}
