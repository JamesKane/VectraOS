// SPDX-License-Identifier: BSD-2-Clause
// Filling a launch's images from a namespace (system §7.1, §11.2): bootfs makes
// the executable Memory, and the launcher passes it on.
#include <launch/launch.h>
#include <ns/ns.h>
#include <rt/string.h>

static int32_t take(struct vx_images *images, struct handle self, struct ns *ns, const char *path)
{
    const char *name = path;
    while (*name == '/')
        name++;
    if (vx_images_find(images, name))
        return 0;
    struct handle memory;
    uint64_t size;
    int32_t result = ns_memory(ns, path, true, &memory, &size);
    if (result)
        return result;
    enum vx_status status = vx_images_put(images, self, name, memory, size);
    return -(int32_t)status;
}

#define LIBRARY_NAME_MAX (VX_IMAGE_PATH_MAX - 5) // after "/lib/"

struct libraries {
    char name[VX_IMAGES_MAX][LIBRARY_NAME_MAX];
    unsigned count;
};

static void note(void *ctx, const char *name, enum node_kind kind)
{
    struct libraries *found = ctx;
    size_t n = strlen(name);
    bool library = (n > 3 && !memcmp(name + n - 3, ".so", 3)) || (n == 2 && !memcmp(name, "ld", 2));
    if (kind != NODE_KIND_FILE || !library || n >= LIBRARY_NAME_MAX ||
        found->count == VX_IMAGES_MAX)
        return;
    memcpy(found->name[found->count++], name, n + 1);
}

int32_t vx_images_from_ns(struct vx_images *images, struct handle self, struct ns *ns,
                          const char *path)
{
    int32_t result = take(images, self, ns, path);
    if (result)
        return result;
    struct libraries found = {};
    result = ns_list(ns, "/lib", note, &found);
    if (result == NODE_ERROR_NOT_FOUND)
        return 0; // a static program's namespace need not have one
    for (unsigned i = 0; !result && i < found.count; i++) {
        char at[VX_IMAGE_PATH_MAX] = "/lib/";
        memcpy(at + 5, found.name[i], strlen(found.name[i]) + 1);
        result = take(images, self, ns, at);
    }
    return result;
}

int32_t vx_proc_register(struct ns *ns, const char *name, struct handle domain,
                         struct handle status, struct handle notes)
{
    struct handle object = {}, page = {}, signal = {};
    enum vx_status result =
        vx_duplicate(domain, VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL, &object);
    if (result == VX_OK)
        result = vx_duplicate(
            status, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE,
            &page);
    if (result == VX_OK && notes.value)
        result = vx_duplicate(notes, VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_RAISE, &signal);
    if (result != VX_OK) {
        if (object.value)
            vx_close(&object);
        if (page.value)
            vx_close(&page);
        return -(int32_t)result;
    }
    return ns_post(ns, "/proc", name, object, page, signal);
}
