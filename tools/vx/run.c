// SPDX-License-Identifier: BSD-2-Clause
// The QEMU boot proof and its verdict (M00-1 §3.8, §4.3).
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <image/image.h>
#include "vx.h"

static const char *find_first(const char *variable, const char *const *paths)
{
    const char *given = getenv(variable);
    if (given && *given)
        return given;
    for (; *paths; paths++) {
        if (exists(*paths))
            return *paths;
    }
    die("not found; set %s", variable);
}

static struct module *module_named(struct config *c, const char *name)
{
    for (size_t i = 0; i < c->graph.n; i++) {
        if (!strcmp(c->graph.m[i]->mod.name, name))
            return c->graph.m[i];
    }
    die("no module %s", name);
}

static const char *make_image(struct config *c, const char *arch)
{
    bool arm = !strcmp(arch, "arm64");
    const char *loader = image_path(c, arch, "efi", module_named(c, "loader"));
    const char *proof = image_path(c, arch, "kernel", module_named(c, "proof"));
    struct image_file files[2] = {
        {.path = arm ? "EFI/BOOT/BOOTAA64.EFI" : "EFI/BOOT/BOOTX64.EFI"},
        {.path = "vectra/proof.elf"},
    };
    files[0].data = (const uint8_t *)read_file(loader, &files[0].size);
    files[1].data = (const uint8_t *)read_file(proof, &files[1].size);
    if (!files[0].data || !files[1].data)
        die("boot programs missing");
    uint8_t *image = xalloc(IMAGE_SIZE);
    const char *error = image_write(image, files, 2);
    if (error)
        die("image: %s", error);
    const char *path = fmt("%s/%s/%s-esp.img", c->build_dir, c->variant, arch);
    write_file(path, image, IMAGE_SIZE);
    free(image);
    return path;
}

// The three lines in order, and no other panic.
static bool passed(const char *log)
{
    const char *up = strstr(log, "proof: up");
    const char *tick = up ? strstr(up, "proof: tick") : nullptr;
    const char *done = tick ? strstr(tick, "panic: proof: done") : nullptr;
    return done && strstr(log, "panic:") == done;
}

int boot(struct config *c, const char *arch)
{
    static const char *const qemu_arm[] = {"/opt/homebrew/bin/qemu-system-aarch64",
                                           "/usr/local/bin/qemu-system-aarch64",
                                           "/usr/bin/qemu-system-aarch64", nullptr};
    static const char *const qemu_amd[] = {"/opt/homebrew/bin/qemu-system-x86_64",
                                           "/usr/local/bin/qemu-system-x86_64",
                                           "/usr/bin/qemu-system-x86_64", nullptr};
    static const char *const edk2_arm[] = {"/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/local/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/share/qemu/edk2-aarch64-code.fd",
                                           "/usr/share/AAVMF/AAVMF_CODE.fd", nullptr};
    static const char *const edk2_amd[] = {"/opt/homebrew/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/local/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/share/qemu/edk2-x86_64-code.fd",
                                           "/usr/share/OVMF/OVMF_CODE_4M.fd",
                                           "/usr/share/OVMF/OVMF_CODE.fd",
                                           nullptr};

    bool arm = !strcmp(arch, "arm64");
    const char *qemu =
        find_first(arm ? "VX_QEMU_ARM64" : "VX_QEMU_AMD64", arm ? qemu_arm : qemu_amd);
    const char *firmware =
        find_first(arm ? "VX_EDK2_ARM64" : "VX_EDK2_AMD64", arm ? edk2_arm : edk2_amd);
    const char *image = make_image(c, arch);

    struct list a = {};
    const char *const common[] = {"-display", "none", "-serial",    "stdio", "-monitor", "none",
                                  "-net",     "none", "-no-reboot", "-m",    "512",      "-drive"};
    push(&a, qemu);
    for (size_t i = 0; i < sizeof common / sizeof *common; i++)
        push(&a, common[i]);
    push(&a, fmt("if=pflash,format=raw,readonly=on,file=%s", firmware));
    push(&a, "-drive");
    push(&a, fmt("file=%s,format=raw,if=none,id=d", image));
    push(&a, "-device");
    push(&a, "virtio-blk-pci,drive=d");
    push(&a, "-M");
    push(&a, arm ? "virt,gic-version=3" : "q35");
    push(&a, "-cpu");
    push(&a, arm ? "cortex-a76" : "IvyBridge");
    if (!arm) {
        push(&a, "-device");
        push(&a, "isa-debug-exit,iobase=0xf4,iosize=4");
    }

    int fd[2];
    int quiet = open("/dev/null", O_WRONLY);
    if (pipe(fd) || quiet < 0)
        die("cannot make a pipe");
    int pid = spawn(a.v, fd[1], quiet);
    close(fd[1]);
    close(quiet);

    static char log[1 << 20];
    size_t n = 0;
    struct timespec start, now;
    clock_gettime(CLOCK_MONOTONIC, &start);
    const char *why = "QEMU exited";
    for (;;) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (now.tv_sec - start.tv_sec >= 60) {
            why = "timeout after 60 s";
            break;
        }
        struct pollfd p = {.fd = fd[0], .events = POLLIN};
        if (poll(&p, 1, 1000) <= 0)
            continue;
        ssize_t got = read(fd[0], log + n, sizeof log - n - 1);
        if (got <= 0)
            break;
        for (ssize_t i = 0; i < got; i++) {
            // Firmware output carries terminal escapes and NULs.
            if (!log[n + (size_t)i])
                log[n + (size_t)i] = ' ';
        }
        n += (size_t)got;
        log[n] = '\0';
        const char *panic = strstr(log, "panic:");
        if (panic && strchr(panic, '\n')) {
            why = "it panicked";
            break;
        }
        if (n == sizeof log - 1) {
            why = "too much output";
            break;
        }
    }
    kill_child(pid);
    close(fd[0]);
    write_file(fmt("%s/%s/%s-serial.log", c->build_dir, c->variant, arch), log, n);

    if (passed(log)) {
        printf("vx: %s boot passed\n", arch);
        return 0;
    }
    size_t from = n;
    for (int lines = 0; from && lines <= 40; from--)
        lines += log[from - 1] == '\n';
    fprintf(stderr, "vx: %s boot failed: %s\n%s\n", arch, why, log + from);
    return 1;
}
