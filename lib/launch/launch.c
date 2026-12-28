// SPDX-License-Identifier: BSD-2-Clause
#include <elf/elf.h>
#include <launch/launch.h>
#include <rt/string.h>

#define PAGE 4096u
#define RW (VX_MAP_READ | VX_MAP_WRITE)

// Where things are in the new domain.
#define IMAGE_AT UINT64_C(0x40000000)
#define START_AT UINT64_C(0x30000000)
#define STACK_AT UINT64_C(0x38000000)
#define IMAGE_LIMIT (UINT64_C(64) << 20)

enum { STACK_PAGES = 16, GRANTS = 16, PRIORITY = 5 };

#if defined(__aarch64__)
#define MACHINE ELF_ARM64
#else
#define MACHINE ELF_AMD64
#endif

// Memory mapped here to be written, then handed to the new domain.
struct staged {
    struct handle memory;
    uint64_t here, length;
};

static enum vx_status stage(struct handle self, uint64_t length, uint32_t flags, struct staged *s)
{
    *s = (struct staged){.length = (length + PAGE - 1) / PAGE * PAGE};
    enum vx_status status = vx_mem_create(s->length / PAGE, flags, 0, &s->memory);
    if (status != VX_OK)
        return status;
    status = vx_map(self, s->memory, 0, s->length, 0, RW, &s->here);
    if (status != VX_OK)
        vx_close(&s->memory);
    return status;
}

static void unstage(struct handle self, struct staged *s)
{
    if (s->here)
        vx_unmap(self, s->here, s->length);
    if (s->memory.value)
        vx_close(&s->memory);
    *s = (struct staged){};
}

// Unmapped here first: the code is never writable and runnable at once.
static enum vx_status hand_over(struct handle self, struct staged *s, struct handle to, uint64_t at,
                                uint32_t access)
{
    vx_unmap(self, s->here, s->length);
    s->here = 0;
    uint64_t got;
    enum vx_status status = vx_map(to, s->memory, 0, s->length, at, access, &got);
    unstage(self, s);
    return status;
}

static enum vx_status load(struct handle self, struct handle domain, const struct elf *elf)
{
    struct staged whole;
    enum vx_status status = stage(self, elf->memory_size, 0, &whole);
    if (status != VX_OK)
        return status;
    if (elf_load(elf, (void *)(uintptr_t)whole.here, IMAGE_AT) != ELF_OK)
        status = VX_INVALID;
    struct elf_segment seg;
    for (unsigned i = 0; status == VX_OK && elf_segment(elf, i, &seg); i++) {
        struct staged part;
        status = stage(self, seg.size, seg.execute ? VX_MEM_EXEC : 0, &part);
        if (status != VX_OK)
            break;
        memcpy((void *)(uintptr_t)part.here, (const char *)(uintptr_t)whole.here + seg.offset,
               seg.size);
        uint32_t access =
            VX_MAP_READ | (seg.write ? VX_MAP_WRITE : 0) | (seg.execute ? VX_MAP_EXEC : 0);
        status = hand_over(self, &part, domain, IMAGE_AT + seg.offset, access);
    }
    unstage(self, &whole);
    return status;
}

static enum vx_status write_block(struct handle self, struct handle domain,
                                  const struct vx_program *p, const struct elf_tls *tls)
{
    struct vx_startup_handle handles[GRANTS + 1] = {};
    uint32_t count = 0;
    vx_handle theirs;
    enum vx_status status = vx_grant(domain,
                                     VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL |
                                         VX_R_DOMAIN_MAP | VX_R_DOMAIN_SPAWN,
                                     domain, &theirs);
    handles[count++] = (struct vx_startup_handle){VX_START_SELF, 0, theirs};
    for (uint32_t i = 0; status == VX_OK && i < p->grant_count; i++) {
        status = vx_grant(p->grants[i].handle, p->grants[i].rights, domain, &theirs);
        handles[count++] = (struct vx_startup_handle){p->grants[i].type, 0, theirs};
    }
    if (status != VX_OK)
        return status;

    size_t name = strlen(p->name) + 1;
    if (name > PAGE / 2)
        return VX_INVALID;
    struct vx_startup head = {.magic = VX_STARTUP_MAGIC,
                              .version = VX_STARTUP_VERSION,
                              .handle_count = count,
                              .handle_offset = sizeof head,
                              .arg_count = 1,
                              .arg_offset = sizeof head + count * sizeof handles[0]};
    head.size = head.arg_offset + (uint32_t)name;
    if (tls) {
        head.tls_address = IMAGE_AT + tls->offset;
        head.tls_file_size = tls->file_size;
        head.tls_size = tls->size;
        head.tls_align = tls->align;
    }
    struct staged block;
    status = stage(self, head.size, 0, &block);
    if (status != VX_OK)
        return status;
    char *at = (char *)(uintptr_t)block.here;
    memcpy(at, &head, sizeof head);
    memcpy(at + head.handle_offset, handles, count * sizeof handles[0]);
    memcpy(at + head.arg_offset, p->name, name);
    return hand_over(self, &block, domain, START_AT, VX_MAP_READ);
}

static enum vx_status start_thread(struct handle domain, uint64_t entry)
{
    struct handle stack, sched = {}, thread = {};
    uint64_t at;
    enum vx_status status = vx_mem_create(STACK_PAGES, 0, 0, &stack);
    if (status != VX_OK)
        return status;
    status = vx_map(domain, stack, 0, STACK_PAGES * (uint64_t)PAGE, STACK_AT, RW, &at);
    vx_close(&stack);
    if (status == VX_OK)
        status = vx_sched_create(VX_SCHED_TIMESHARE, PRIORITY, 2000, 0, 0, &sched);
    if (status == VX_OK)
        status = vx_thread_create(domain, sched, entry, STACK_AT + STACK_PAGES * (uint64_t)PAGE,
                                  START_AT, 0, &thread, nullptr);
    if (status == VX_OK)
        status = vx_thread_start(thread);
    if (thread.value)
        vx_close(&thread);
    if (sched.value)
        vx_close(&sched);
    return status;
}

enum vx_status vx_launch(struct handle self, const struct vx_program *p, struct handle *domain,
                         const char **why)
{
    const char *unused;
    why = why ? why : &unused;
    *domain = (struct handle){};
    *why = "the program";
    struct elf elf;
    struct elf_tls tls;
    if (p->grant_count > GRANTS ||
        elf_open(&elf, p->elf, p->elf_size, MACHINE, IMAGE_LIMIT) != ELF_OK)
        return VX_INVALID;
    enum elf_error found = elf_tls(&elf, &tls);
    if (found != ELF_OK && found != ELF_NO_TLS)
        return VX_INVALID;

    *why = "domain_create";
    enum vx_status status =
        vx_domain_create(p->authorities, p->max_priority, p->budget_pages, domain);
    if (status != VX_OK)
        return status;
    *why = "loading";
    status = load(self, *domain, &elf);
    if (status == VX_OK) {
        *why = "the startup block";
        status = write_block(self, *domain, p, found == ELF_OK ? &tls : nullptr);
    }
    if (status == VX_OK) {
        *why = "the first thread";
        status = start_thread(*domain, IMAGE_AT + elf.entry);
    }
    if (status != VX_OK) {
        vx_domain_kill(*domain, 0);
        vx_close(domain);
    }
    return status;
}

enum vx_status vx_wait_dead(struct handle domain, uint64_t deadline, struct vx_domain_status *out)
{
    *out = (struct vx_domain_status){};
    struct handle ended;
    enum vx_status status = vx_endpoint_create(&ended);
    if (status != VX_OK)
        return status;
    status = vx_domain_watch(domain, ended, 0);
    if (status == VX_OK) {
        VX_INCOMING(in); // the notice has no token
        status = vx_recv(ended, &in, deadline, 0);
    }
    vx_close(&ended);
    enum vx_status info = vx_domain_info(domain, out);
    return status == VX_OK ? info : status;
}
