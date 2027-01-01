// SPDX-License-Identifier: BSD-2-Clause
// The node files (M05-1 S6, §3.4): the launcher holds the pack the boot stage
// made and serves one file of it, decoded, to the service whose manifest names
// the resource, as /node/<name>. The tree is /node/<name>/<name>, and each
// holder has its own directory mounted at /node, so that one with two of the
// resources sees both. Nobody is handed the pack.
#include <bootimg/bootimg.h>
#include <node/client.h>
#include <rt/format.h>
#include <rt/string.h>
#include <slot/slot.h>
#include <urt/runtime.h>
#include "nodefiles.h"

// A trust list is written whole, in one write: 32 entries are far below this.
#define TRUST_MAX 8192
static_assert(TRUST_MAX <= NODE_MAX_IO);

struct node_file {
    const char *name;
    uint32_t rights;
    // In the pack, which stays mapped so that there is no second copy, or in
    // `written`. Empty: no pair, or neither copy is good.
    const uint8_t *body;
    size_t length;
};

static struct node_file files[] = {
    {.name = "key", .rights = NODE_RIGHTS_READ},
    {.name = "trust", .rights = NODE_RIGHTS_READ | NODE_RIGHTS_WRITE},
    {.name = "net", .rights = NODE_RIGHTS_READ},
};

// The trust list as last written: served from here, and taken to the disk by
// update.c where this boot may.
static uint8_t written[TRUST_MAX];

static uint64_t size_of(void *ctx)
{
    return ((const struct node_file *)ctx)->length;
}

static enum node_error read_file(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)open;
    const struct node_file *f = ctx;
    *count = 0;
    if (offset < f->length) {
        *count = f->length - offset < max ? (uint32_t)(f->length - offset) : max;
        memcpy(buffer, f->body + offset, *count);
    }
    return NODE_OK;
}

// A write is the whole body.
static enum node_error write_file(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)open;
    struct node_file *f = ctx;
    *count = 0;
    if (offset)
        return NODE_ERROR_INVALID;
    if (size > sizeof written)
        return NODE_ERROR_NO_SPACE;
    if (size)
        memcpy(written, data, size);
    f->body = written;
    f->length = size;
    *count = size;
    node_file_written(written, size);
    return NODE_OK;
}

// The pack as mapped, and the rebuilt one.
static const uint8_t *packed;
static size_t packed_size;
static uint8_t repacked[8 * TRUST_MAX];
static uint8_t trust_copy[TRUST_MAX + 64];

const void *node_files_pack(size_t *length)
{
    *length = packed ? packed_size : 0;
    struct node_file *trust = &files[1];
    if (!packed || trust->body != written)
        return packed;
    // The list as written becomes the newest copy of its pair, as a write to
    // the ESP will make it.
    struct bootimg_entry e[16], copy[2] = {};
    static char names[16][BOOTIMG_NAME_MAX + 1];
    struct bootimg_file file[17];
    size_t n = 0;
    for (uint32_t i = 0; i < 16 && bootimg_entry(packed, packed_size, i, &e[i]); i++, n++) {
        memcpy(names[i], e[i].name, e[i].name_length);
        names[i][e[i].name_length] = '\0';
        file[i] = (struct bootimg_file){names[i], e[i].data, e[i].size};
        if (!strcmp(names[i], "trust.0"))
            copy[0] = e[i];
        if (!strcmp(names[i], "trust.1"))
            copy[1] = e[i];
    }
    struct slot_envelope_pair pair;
    slot_envelope_pick(copy[0].data, copy[0].size, copy[1].data, copy[1].size, &pair);
    size_t used =
        slot_envelope_encode(pair.next_seq, written, trust->length, trust_copy, sizeof trust_copy);
    const char *name = pair.target ? "trust.1" : "trust.0";
    size_t at = 0;
    while (at < n && strcmp(file[at].name, name) != 0)
        at++;
    file[at] = (struct bootimg_file){name, trust_copy, used};
    if (at == n)
        n++;
    size_t size = used ? bootimg_write(repacked, sizeof repacked, file, n) : 0;
    if (!size) {
        vx_print("launcher: the trust list is not handed on");
        return packed;
    }
    *length = size;
    return repacked;
}

// Reading takes nothing and never waits: pure, as a whole-file read asks.
static const struct nodetree_file_ops read_ops = {.size = size_of, .read = read_file, .pure = true};
static const struct nodetree_file_ops write_ops = {
    .size = size_of, .read = read_file, .write = write_file, .pure = true};

// The current body of the pair name.0 and name.1 in the pack.
static void decode(const void *pack, size_t size, struct node_file *f)
{
    struct bootimg_entry copy[2] = {};
    for (unsigned i = 0; i < 2; i++) {
        char name[16];
        size_t n = vx_snprintf(name, sizeof name, "%s.%u", f->name, i);
        name[n] = '\0';
        if (!bootimg_find(pack, size, name, &copy[i]))
            copy[i] = (struct bootimg_entry){};
    }
    struct slot_envelope_pair pair;
    slot_envelope_pick(copy[0].data, copy[0].size, copy[1].data, copy[1].size, &pair);
    f->body = pair.current.body;
    f->length = pair.current.length;
}

void node_files_setup(struct treenode *root)
{
    struct handle pack = vx_startup_handle(VX_START_NODE_FILES);
    struct vx_info_result info = {};
    uint64_t at = 0;
    bool mapped = pack.value && vx_info(pack, &info) == VX_OK &&
                  vx_map(vx_self(), pack, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK;
    if (pack.value && !mapped)
        vx_print("launcher: the node files cannot be read");
    if (mapped) {
        packed = (const uint8_t *)(uintptr_t)at;
        packed_size = info.a * VX_PAGE_SIZE;
    }

    struct treenode *node = nodetree_add_dir(root, "node");
    for (unsigned i = 0; i < sizeof files / sizeof *files; i++) {
        struct node_file *f = &files[i];
        if (mapped)
            decode((const void *)(uintptr_t)at, info.a * VX_PAGE_SIZE, f);
        bool writable = f->rights & NODE_RIGHTS_WRITE;
        struct treenode *dir = node ? nodetree_add_dir(node, f->name) : nullptr;
        struct treenode *file =
            dir ? nodetree_add_file(dir, f->name, writable ? &write_ops : &read_ops, f) : nullptr;
        if (!file)
            vx_exits(2, "launcher: no tree");
        nodetree_set_rights(file, f->rights);
    }
}
