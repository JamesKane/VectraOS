// SPDX-License-Identifier: BSD-2-Clause
#include <bootimg/bootimg.h>
#include <bootstart/bootstart.h>
#include <launch/launch.h>

#define PAGE VX_PAGE_SIZE
#define LAUNCHER "bin/launcher"
// What the launcher and all it starts may use: 384 MiB. Each service is given a
// budget of 32 MiB out of it.
#define LAUNCHER_PAGES 98304

enum vx_status bootstart_launcher(struct handle self, struct handle boot_image, struct handle log,
                                  struct handle *node_files, struct handle boot_facts,
                                  struct handle panic_record,
                                  uint64_t *code, const char **why)
{
    *code = 1;
    *why = "the boot image";
    struct vx_info_result info;
    uint64_t at = 0;
    enum vx_status status = vx_info(boot_image, &info);
    if (status == VX_OK)
        status = vx_map(self, boot_image, 0, info.a * PAGE, 0, VX_MAP_READ, &at);
    if (status != VX_OK)
        return status;
    struct bootimg_entry e;
    if (!bootimg_find((const void *)(uintptr_t)at, info.a * PAGE, LAUNCHER, &e)) {
        vx_unmap(self, at, info.a * PAGE);
        return VX_UNSUPPORTED;
    }
    struct vx_grant_spec grants[5] = {
        {VX_START_BOOT_IMAGE, boot_image, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ},
        {VX_START_LOG, log, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ},
        // Read only, and not to be passed on.
    };
    uint32_t granted = 2;
    if (node_files->value) {
        grants[granted++] = (struct vx_grant_spec){VX_START_NODE_FILES, *node_files,
                                                   VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }
    if (boot_facts.value) {
        grants[granted++] = (struct vx_grant_spec){VX_START_BOOT_FACTS, boot_facts,
                                                   // GRANT: the ESP service is told too.
                                                   VX_R_GRANT | VX_R_INSPECT |
                                                       VX_R_MEMORY_MAP_READ};
    }
    if (panic_record.value) {
        grants[granted++] = (struct vx_grant_spec){VX_START_PANIC_RECORD, panic_record,
                                                   VX_R_INSPECT | VX_R_MEMORY_MAP_READ};
    }
    const struct vx_program program = {.elf = e.data,
                                       .elf_size = e.size,
                                       .name = "launcher",
                                       .authorities = VX_AUTH_LOG | VX_AUTH_MINT_EXEC |
                                                      VX_AUTH_HEARTBEAT | VX_AUTH_HARDWARE |
                                                      VX_AUTH_WARM_BOOT,
                                       .max_priority = 32,
                                       .budget_pages = LAUNCHER_PAGES,
                                       .grants = grants,
                                       .grant_count = granted};
    struct handle domain;
    status = vx_launch(self, &program, &domain, why);
    vx_unmap(self, at, info.a * PAGE);
    if (node_files->value)
        vx_close(node_files);
    if (status != VX_OK)
        return status;
    struct vx_domain_status s;
    status = vx_wait_dead(domain, 0, &s);
    if (status == VX_OK)
        *code = s.cause == VX_CAUSE_EXIT ? s.code : s.code ? s.code : 1;
    vx_close(&domain);
    return status;
}
