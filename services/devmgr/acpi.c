// SPDX-License-Identifier: BSD-2-Clause
// What the ACPI namespace says (M06-1 §4.3): the definition blocks are copied
// into memory, acpid runs them in a domain of its own, and its answer is read
// once it is dead. Nothing it says is believed unchecked.
#include "devmgr.h"
#include <acpidev/acpidev.h>
#include <launch/launch.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>

#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define TABLE_MAX (1u << 20)
#define TABLES_MAX (2u << 20)
#define ACPID_BUDGET 2048 // pages
#define ACPID_STACK 64
// Less than the 10 s of silence the launcher ends a service for: devmgr serves
// nothing until acpid has ended.
#define ACPID_NS UINT64_C(5000000000)

// The answer as it was when acpid ended: ours alone.
static alignas(8) uint8_t answer[ACPIDEV_BYTES];

static uint8_t *map_own(struct handle memory, uint64_t length)
{
    uint64_t at = 0;
    return vx_map(vx_self(), memory, 0, length, 0, VX_MAP_READ | VX_MAP_WRITE, &at) == VX_OK
               ? (uint8_t *)(uintptr_t)at
               : nullptr;
}

// The tables, as acpid reads them; returns the memory's length, 0 if none.
static uint64_t copy_tables(const struct acpi_platform *p, const struct acpi_memory *m,
                            struct handle *memory)
{
    uint64_t bytes = 8;
    for (uint32_t i = 0; i < p->amls; i++) {
        uint32_t n = p->aml[i].length;
        if (n && n <= TABLE_MAX && bytes + n <= TABLES_MAX)
            bytes += ((uint64_t)n + 7) & ~(uint64_t)7;
    }
    if (bytes == 8 || !p->aml[0].length)
        return 0;
    uint64_t length = (bytes + PAGE - 1) & ~(PAGE - 1);
    if (vx_mem_create(length / PAGE, 0, 0, memory) != VX_OK)
        return 0;
    uint8_t *to = map_own(*memory, length);
    if (!to)
        return 0;
    uint64_t at = 8;
    uint32_t left_out = p->aml_left_out;
    for (uint32_t i = 0; i < p->amls; i++) {
        uint32_t n = p->aml[i].length;
        const void *from = n && n <= TABLE_MAX && at + n <= bytes
                               ? m->map(m->context, p->aml[i].base, n)
                               : nullptr;
        if (!from) {
            left_out++;
            continue;
        }
        memcpy(to + at, from, n);
        memcpy(to + at + 4, &n, 4); // what was checked, whatever the table says now
        at += ((uint64_t)n + 7) & ~(uint64_t)7;
    }
    const uint32_t head[2] = {(uint32_t)at, left_out};
    memcpy(to, head, sizeof head);
    (void)vx_unmap(vx_self(), (uint64_t)(uintptr_t)to, length);
    return length;
}

const char *acpi_fault(void)
{
#if VX_DEBUG
    for (unsigned i = 1; vx_arg(i); i++) {
        if (!strcmp(vx_arg(i), "acpid-die"))
            return "die";
        if (!strcmp(vx_arg(i), "acpid-hang"))
            return "hang";
    }
#endif
    return nullptr;
}

static bool run(struct handle tables, uint64_t length, struct handle out)
{
    static struct vx_images images;
    struct ns *ns = devmgr_ns();
    if (!ns || vx_images_from_ns(&images, vx_self(), ns, "/bin/acpid") != 0) {
        vx_print("devmgr: no acpid");
        return false;
    }
    char size[24];
    vx_snprintf(size, sizeof size, "%llu", (unsigned long long)length);
    const char *const args[] = {size, acpi_fault()};
    const struct vx_grant_spec grant[] = {
        {VX_START_DEVICE, tables, VX_R_INSPECT | VX_R_MEMORY_MAP_READ},
        {VX_START_DEVICE, out, VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE}};
    const char *const names[] = {"tables", "answer"};
    struct handle status_page = {}, domain = {};
    const struct vx_program program = {.image = "bin/acpid",
                                       .name = "acpid",
                                       .args = args,
                                       .arg_count = acpi_fault() ? 2 : 1,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 6,
                                       .priority = 6,
                                       .stack_pages = ACPID_STACK,
                                       .budget_pages = ACPID_BUDGET,
                                       .grants = grant,
                                       .grant_count = 2,
                                       .grant_names = names,
                                       .images = &images,
                                       .status = &status_page};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    bool ran = false;
    if (status == VX_OK) {
        struct vx_domain_status end = {};
        status = vx_wait_dead(domain, devmgr_now() + ACPID_NS, &end);
        ran = status == VX_OK && end.cause == VX_CAUSE_EXIT && !end.code;
        if (status != VX_OK) {
            vx_print("devmgr: acpid did not end: %d", status);
            (void)vx_domain_kill(domain, 1);
            (void)vx_wait_dead(domain, devmgr_now() + ACPID_NS / 10, &end);
        } else if (!ran) {
            vx_print("devmgr: acpid failed: cause %u code %llu", end.cause,
                     (unsigned long long)end.code);
        }
        vx_close(&domain);
        vx_close(&status_page);
    } else {
        vx_print("devmgr: acpid: %s: %d", why, status);
    }
    vx_images_close(&images);
    return ran;
}

const void *acpi_ask(const struct acpi_platform *p, const struct acpi_memory *m)
{
    struct handle tables = {}, out = {};
    uint64_t length = copy_tables(p, m, &tables);
    const void *result = nullptr;
    uint8_t *shared = nullptr;
    if (length && vx_mem_create(ACPIDEV_BYTES / PAGE, 0, 0, &out) == VX_OK &&
        (shared = map_own(out, ACPIDEV_BYTES)) && run(tables, length, out)) {
        memcpy(answer, shared, sizeof answer);
        if (acpidev_check(answer, sizeof answer))
            result = answer;
        else
            vx_print("devmgr: acpid's answer is malformed");
    }
    if (shared)
        (void)vx_unmap(vx_self(), (uint64_t)(uintptr_t)shared, ACPIDEV_BYTES);
    vx_close(&tables);
    vx_close(&out);
    return result;
}
