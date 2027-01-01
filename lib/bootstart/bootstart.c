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
    const struct vx_grant_spec grants[] = {
        {VX_START_BOOT_IMAGE, boot_image, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ},
        {VX_START_LOG, log, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ},
    };
    const struct vx_program program = {.elf = e.data,
                                       .elf_size = e.size,
                                       .name = "launcher",
                                       .authorities = VX_AUTH_LOG | VX_AUTH_MINT_EXEC |
                                                      VX_AUTH_HEARTBEAT | VX_AUTH_HARDWARE,
                                       .max_priority = 32,
                                       .budget_pages = LAUNCHER_PAGES,
                                       .grants = grants,
                                       .grant_count = sizeof grants / sizeof *grants};
    struct handle domain;
    status = vx_launch(self, &program, &domain, why);
    vx_unmap(self, at, info.a * PAGE);
    if (status != VX_OK)
        return status;
    struct vx_domain_status s;
    status = vx_wait_dead(domain, 0, &s);
    if (status == VX_OK)
        *code = s.cause == VX_CAUSE_EXIT ? s.code : s.code ? s.code : 1;
    vx_close(&domain);
    return status;
}
