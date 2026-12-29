// SPDX-License-Identifier: BSD-2-Clause
// bootfs (storage §4.8): the boot image as a read-only tree. A file's `memory`
// is a copy: under bin/ and lib/ one executable Memory a content, the same one to
// every process, so that text is shared (system §11.6); elsewhere one that
// cannot run. It keeps no state: a restart is free.
//
// Started with the boot image and the endpoint to serve (VX_START_BOOT_IMAGE,
// VX_START_EXPORT). Each argument, and each write to /ctl by the endpoint's
// holder, is one grant command (nodeserve_command).
#include <bootimg/bootimg.h>
#include <nodeserve/nodeserve.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define PAGE VX_PAGE_SIZE
enum { FILES_MAX = 256 };

struct file {
    const uint8_t *data;
    uint32_t size;
    bool executable;
    struct handle copy; // made when first asked for
};

static struct {
    struct file file[FILES_MAX];
    uint32_t files, copies;
    struct nodetree *tree;
    struct nodeserve serve;
    struct dispatcher loop;
} fs;

// ---- memory ----

static enum vx_status make_copy(struct file *f)
{
    // One object a content (system §11.6).
    for (uint32_t i = 0; i < fs.files; i++) {
        const struct file *g = &fs.file[i];
        if (g->copy.value && g->executable == f->executable && g->size == f->size &&
            !memcmp(g->data, f->data, f->size))
            return vx_duplicate(g->copy,
                                VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ |
                                    (f->executable ? VX_R_MEMORY_MAP_EXEC : 0),
                                &f->copy);
    }
    uint64_t length = (f->size + (uint64_t)PAGE - 1) / PAGE * PAGE, at = 0;
    struct handle memory;
    enum vx_status status =
        vx_mem_create(length / PAGE, f->executable ? VX_MEM_EXEC : 0, 0, &memory);
    if (status != VX_OK)
        return status;
    status = vx_map(vx_self(), memory, 0, length, 0, VX_MAP_READ | VX_MAP_WRITE, &at);
    if (status == VX_OK) {
        memcpy((void *)(uintptr_t)at, f->data, f->size);
        // The kernel publishes code once no mapping can write it.
        status = vx_unmap(vx_self(), at, length);
    }
    if (status == VX_OK)
        status = vx_attenuate(memory, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ |
                                          (f->executable ? VX_R_MEMORY_MAP_EXEC : 0));
    if (status != VX_OK) {
        vx_close(&memory);
        return status;
    }
    f->copy = memory;
    fs.copies++;
    return VX_OK;
}

// The tree's "memory" of a file is its number here, from 1.
static enum vx_status share(void *ctx, struct handle memory, bool executable, struct handle *out)
{
    (void)ctx;
    struct file *f = &fs.file[memory.value - 1];
    if (!f->size)
        return VX_INVALID;
    if (!f->copy.value) {
        enum vx_status status = make_copy(f);
        if (status != VX_OK)
            return status;
    }
    return vx_duplicate(f->copy,
                        VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ |
                            (executable ? VX_R_MEMORY_MAP_EXEC : 0),
                        out);
}

// ---- commands ----

static enum node_error control(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    // The grants are the launcher's alone.
    if (nodetree_session_grant(nodetree_caller(fs.tree)))
        return NODE_ERROR_DENIED;
    return nodeserve_command(&fs.serve, text, n);
}

static void state(void *ctx, struct nodetree_text *out)
{
    (void)ctx;
    nodetree_printf(out, "files %u copies %u\n", fs.files, fs.copies);
}

// ---- the tree ----

// Adds the image's file under its path, with the directories above it.
static bool add(const struct bootimg_entry *e)
{
    if (fs.files == FILES_MAX || e->name_length > BOOTIMG_NAME_MAX)
        return false;
    char name[BOOTIMG_NAME_MAX + 1] = {};
    memcpy(name, e->name, e->name_length);
    struct treenode *dir = nodetree_root(fs.tree);
    char *part = name;
    for (char *c = name; *c; c++) {
        if (*c != '/')
            continue;
        *c = '\0';
        char path[BOOTIMG_NAME_MAX + 2] = "/";
        memcpy(path + 1, name, (size_t)(c - name) + 1);
        for (char *p = path + 1; p < path + 1 + (c - name); p++) {
            if (!*p)
                *p = '/';
        }
        struct treenode *found = nodetree_at(fs.tree, path);
        dir = found ? found : nodetree_add_dir(dir, part);
        if (!dir)
            return false;
        part = c + 1;
    }
    struct file *f = &fs.file[fs.files];
    bool program = !memcmp(e->name, "bin/", 4) || !memcmp(e->name, "lib/", 4);
    *f = (struct file){.data = e->data, .size = e->size, .executable = program};
    const struct nodetree_memory memory = {.memory = {fs.files + 1},
                                           .data = (uint8_t *)e->data, // never written
                                           .size = e->size,
                                           .capacity = e->size,
                                           .executable = program};
    if (!nodetree_add_memory(dir, part, &memory))
        return false;
    fs.files++;
    return true;
}

int vx_main(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct handle endpoint = vx_startup_handle(VX_START_EXPORT);
    struct vx_info_result info;
    uint64_t at = 0;
    if (!endpoint.value || vx_info(image, &info) != VX_OK ||
        vx_map(vx_self(), image, 0, info.a * PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        vx_exits(1, "bootfs: no boot image or endpoint");
    fs.tree =
        nodetree_new(&(struct nodetree_config){.heap = nodeserve_heap, .share_memory = share});
    if (!fs.tree)
        vx_exits(2, "bootfs: no memory");
    struct treenode *root = nodetree_root(fs.tree);
    struct bootimg_entry entry;
    for (uint32_t i = 0; bootimg_entry((const void *)(uintptr_t)at, info.a * PAGE, i, &entry);
         i++) {
        if (!add(&entry))
            vx_print("bootfs: left out entry %u", i);
    }
    if (!nodetree_add_text(root, "status", state, nullptr, nullptr) ||
        !nodetree_add_text(root, "ctl", nullptr, control, nullptr))
        vx_exits(2, "bootfs: the image has a status or ctl of its own");
    if (dispatch_init(&fs.loop, &(struct dispatch_config){}) != VX_OK ||
        nodeserve_start(&fs.serve, &(struct nodeserve_config){.self = vx_self(),
                                                              .endpoint = endpoint,
                                                              .tree = fs.tree,
                                                              .dispatcher = &fs.loop}) != VX_OK)
        vx_exits(2, "bootfs: cannot serve");
    for (unsigned i = 1; vx_arg(i); i++) {
        if (nodeserve_command(&fs.serve, vx_arg(i), strlen(vx_arg(i))) != NODE_OK)
            vx_print("bootfs: refused '%s'", vx_arg(i));
    }
    dispatch_run(&fs.loop);
    vx_exits(3, "bootfs: the loop ended");
}
