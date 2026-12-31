// SPDX-License-Identifier: BSD-2-Clause
#include <elf/elf.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <sha256/sha256.h>

#define PAGE 4096u
#define RW (VX_MAP_READ | VX_MAP_WRITE)

// Where things are in the new domain.
#define IMAGE_AT UINT64_C(0x40000000)
#define START_AT UINT64_C(0x30000000)
// Where ld goes, at random: above the static images, below what ld itself uses.
#define LOADER_AT UINT64_C(0x800000000)
#define LOADER_END UINT64_C(0x900000000)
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

// The file a domain is loaded from: its bytes mapped here, and the same as
// executable Memory, which its code is mapped from.
struct file {
    const uint8_t *bytes;
    size_t size;
    struct handle memory;
};

// A writable segment is a copy. The rest is mapped from the file, so that it is
// shared and nothing has to make memory executable; only where the file does not
// hold the segment as loaded (none that vx links) is it copied too.
static enum vx_status load(struct handle self, struct handle domain, const struct elf *elf,
                           const struct file *file, uint64_t base)
{
    struct staged whole;
    enum vx_status status = stage(self, elf->memory_size, 0, &whole);
    if (status != VX_OK)
        return status;
    const uint8_t *loaded = (const uint8_t *)(uintptr_t)whole.here;
    if (elf_load(elf, (void *)(uintptr_t)whole.here, base) != ELF_OK)
        status = VX_INVALID;
    struct elf_segment seg;
    for (unsigned i = 0; status == VX_OK && elf_segment(elf, i, &seg); i++) {
        uint32_t access =
            VX_MAP_READ | (seg.write ? VX_MAP_WRITE : 0) | (seg.execute ? VX_MAP_EXEC : 0);
        uint64_t pages = (file->size + PAGE - 1) / PAGE * PAGE, got;
        if (!seg.write && seg.file_offset % PAGE == 0 && seg.file_offset <= pages &&
            seg.size <= pages - seg.file_offset && seg.file_size <= file->size - seg.file_offset &&
            !memcmp(loaded + seg.offset, file->bytes + seg.file_offset, seg.file_size)) {
            status = vx_map(domain, file->memory, seg.file_offset, seg.size, base + seg.offset,
                            access, &got);
            continue;
        }
        struct staged part;
        status = stage(self, seg.size, seg.execute ? VX_MEM_EXEC : 0, &part);
        if (status != VX_OK)
            break;
        memcpy((void *)(uintptr_t)part.here, loaded + seg.offset, seg.size);
        status = hand_over(self, &part, domain, base + seg.offset, access);
    }
    unstage(self, &whole);
    return status;
}

static bool same_text(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a == *b;
}

const struct vx_image *vx_images_find(const struct vx_images *images, const char *path)
{
    for (unsigned i = 0; i < images->count; i++) {
        if (same_text(images->image[i].path, path))
            return &images->image[i];
    }
    return nullptr;
}

static const struct vx_image *by_content(const struct vx_images *images, const uint8_t hash[32],
                                         size_t size)
{
    for (unsigned i = 0; i < images->count; i++) {
        if (images->image[i].size == size && !memcmp(images->image[i].hash, hash, 32))
            return &images->image[i];
    }
    return nullptr;
}

static void digest(const void *bytes, size_t size, uint8_t out[32])
{
    struct sha256 s;
    sha256_init(&s);
    sha256_update(&s, bytes, size);
    sha256_final(&s, out);
}

// Written through a mapping of our own, which is gone before anyone gets a
// handle: and the handle kept has no MAP_WRITE.
static enum vx_status make_exec(struct handle self, const void *bytes, size_t size,
                                struct handle *out)
{
    struct staged s;
    enum vx_status status = stage(self, size, VX_MEM_EXEC, &s);
    if (status != VX_OK)
        return status;
    memcpy((void *)(uintptr_t)s.here, bytes, size);
    status = vx_unmap(self, s.here, s.length);
    if (status == VX_OK)
        status = vx_attenuate(s.memory, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ |
                                            VX_R_MEMORY_MAP_EXEC);
    if (status != VX_OK) {
        vx_close(&s.memory);
        return status;
    }
    *out = s.memory;
    return VX_OK;
}

enum vx_status vx_images_add(struct vx_images *images, struct handle self, const char *path,
                             const void *bytes, size_t size)
{
    size_t length = strlen(path);
    if (!size || length >= VX_IMAGE_PATH_MAX)
        return VX_INVALID;
    if (vx_images_find(images, path))
        return VX_BUSY;
    if (images->count == VX_IMAGES_MAX)
        return VX_LIMIT;
    struct vx_image *image = &images->image[images->count];
    *image = (struct vx_image){.size = size};
    memcpy(image->path, path, length + 1);
    digest(bytes, size, image->hash);

    const struct vx_image *same = by_content(images, image->hash, size);
    if (same) {
        enum vx_status status = vx_duplicate(
            same->memory, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_EXEC,
            &image->memory);
        images->count += status == VX_OK;
        return status;
    }
    enum vx_status status = make_exec(self, bytes, size, &image->memory);
    if (status != VX_OK)
        return status;
    images->count++;
    return VX_OK;
}

bool vx_memory_steady(struct handle memory, uint64_t pages, uint32_t flags)
{
    struct vx_info_result info;
    return vx_info(memory, &info) == VX_OK && info.kind == VX_KIND_MEMORY && info.a >= pages &&
           !(info.b & (VX_MEM_PAGED | VX_MEM_RESIZABLE | VX_MEM_UNCACHED)) &&
           (info.b & flags) == flags;
}

enum vx_status vx_images_put(struct vx_images *images, struct handle self, const char *path,
                             struct handle memory, size_t size)
{
    size_t length = strlen(path);
    uint64_t at = 0, mapped = (size + PAGE - 1) / PAGE * PAGE;
    enum vx_status status = VX_OK;
    if (!size || size > SIZE_MAX - PAGE || length >= VX_IMAGE_PATH_MAX ||
        !vx_memory_steady(memory, mapped / PAGE, 0))
        status = VX_INVALID;
    else if (vx_images_find(images, path))
        status = VX_BUSY;
    else if (images->count == VX_IMAGES_MAX)
        status = VX_LIMIT;
    else
        status = vx_map(self, memory, 0, mapped, 0, VX_MAP_READ, &at);
    if (status != VX_OK) {
        vx_close(&memory);
        return status;
    }
    struct vx_image *image = &images->image[images->count++];
    *image = (struct vx_image){.size = size, .memory = memory};
    memcpy(image->path, path, length + 1);
    digest((const void *)(uintptr_t)at, size, image->hash);
    vx_unmap(self, at, mapped);
    return VX_OK;
}

void vx_images_close(struct vx_images *images)
{
    for (unsigned i = 0; i < images->count; i++)
        vx_close(&images->image[i].memory);
    images->count = 0;
}

// The path of a file with these bytes, adding it under the name if need be.
static enum vx_status image_of(struct handle self, struct vx_images *images, const char *name,
                               const void *bytes, size_t size, const struct vx_image **out)
{
    uint8_t hash[32];
    digest(bytes, size, hash);
    if ((*out = by_content(images, hash, size)))
        return VX_OK;
    enum vx_status status = vx_images_add(images, self, name, bytes, size);
    *out = status == VX_OK ? &images->image[images->count - 1] : nullptr;
    return status;
}

static bool library(const struct vx_image *image)
{
    return !memcmp(image->path, "lib/", 4) && !same_text(image->path, VX_IMAGE_LOADER);
}

// The strings of a startup block, gathered before it is made.
enum { NAMES = 1 + VX_IMAGES_MAX + 2 * VX_LAUNCH_NS + VX_LAUNCH_GRANTS + 1 };

struct block {
    struct vx_startup_handle
        handle[1 + VX_LAUNCH_GRANTS + VX_LAUNCH_NS + VX_LAUNCH_FDS + 3 + 1 + VX_IMAGES_MAX];
    const char *name[NAMES];
    uint32_t handles, names;
    struct handle domain;
};

static uint32_t add_name(struct block *b, const char *name)
{
    b->name[b->names] = name;
    return b->names++;
}

static enum vx_status give(struct block *b, uint32_t type, uint32_t arg, uint32_t flags,
                           struct handle h, uint32_t rights)
{
    vx_handle theirs;
    enum vx_status status = vx_grant(h, rights, b->domain, &theirs);
    if (status == VX_OK)
        b->handle[b->handles++] = (struct vx_startup_handle){type | arg << 16, flags, theirs};
    return status;
}

// Every handle of the new domain's, and the names that go with them. `program`
// is the dynamic program's image, or null.
static enum vx_status grant_all(struct block *b, const struct vx_program *p,
                                const struct vx_image *program, struct handle status_page,
                                struct handle notes)
{
    enum vx_status status = give(b, VX_START_SELF, 0, 0, b->domain,
                                 VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL |
                                     VX_R_DOMAIN_MAP | VX_R_DOMAIN_SPAWN);
    for (uint32_t i = 0; status == VX_OK && i < p->grant_count; i++) {
        const struct vx_grant_spec *g = &p->grants[i];
        status = give(b, g->type, p->grant_names ? add_name(b, p->grant_names[i]) : 0, 0, g->handle,
                      g->rights);
    }
    for (uint32_t i = 0; status == VX_OK && i < p->ns_count; i++) {
        const struct vx_ns_grant *m = &p->ns[i];
        uint32_t at = add_name(b, m->path);
        add_name(b, m->subpath ? m->subpath : "");
        status = give(b, VX_START_NSDIR, at, m->create ? VX_STARTUP_NS_CREATE : 0, m->handle,
                      VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL);
    }
    for (uint32_t i = 0; status == VX_OK && i < p->fd_count; i++) {
        if (p->fd[i].value)
            status =
                give(b, VX_START_FD, i, 0, p->fd[i], VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL);
    }
    if (status == VX_OK && p->export.value)
        status = give(b, VX_START_EXPORT, 0, 0, p->export, VX_R_ENDPOINT_REPLY | VX_R_INSPECT);
    if (status == VX_OK && status_page.value)
        status = give(b, VX_START_STATUS, 0, 0, status_page,
                      VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE);
    if (status == VX_OK && notes.value)
        status = give(b, VX_START_NOTES, 0, 0, notes, VX_R_INSPECT | VX_R_SIGNAL_WAIT);
    for (unsigned i = 0; status == VX_OK && program && i <= p->images->count; i++) {
        const struct vx_image *image = i ? &p->images->image[i - 1] : program;
        if (i && !library(image))
            continue;
        status = give(b, i ? VX_START_IMAGE : VX_START_PROGRAM, add_name(b, image->path), 0,
                      image->memory, VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_EXEC);
    }
    return status;
}

static size_t strings_size(const char *const *s, uint32_t count)
{
    size_t total = 0;
    for (uint32_t i = 0; i < count; i++)
        total += strlen(s[i]) + 1;
    return total;
}

static char *put_strings(char *at, const char *const *s, uint32_t count)
{
    for (uint32_t i = 0; i < count; i++) {
        size_t n = strlen(s[i]) + 1;
        memcpy(at, s[i], n);
        at += n;
    }
    return at;
}

#define BLOCK_MAX (64u * 1024)

static enum vx_status write_block(struct handle self, const struct vx_program *p, struct block *b,
                                  const struct elf_tls *tls)
{
    uint32_t cwd = p->cwd ? add_name(b, p->cwd) + 1 : 0;
    size_t first = strlen(p->name) + 1;
    size_t args = first + strings_size(p->args, p->arg_count);
    size_t names = strings_size(b->name, b->names);
    size_t handles = b->handles * sizeof b->handle[0];
    if (args > BLOCK_MAX / 2 || names > BLOCK_MAX / 2 - handles)
        return VX_LIMIT;
    struct vx_startup head = {.magic = VX_STARTUP_MAGIC,
                              .version = VX_STARTUP_VERSION,
                              .handle_count = b->handles,
                              .handle_offset = sizeof head,
                              .arg_count = 1 + p->arg_count,
                              .arg_offset = (uint32_t)(sizeof head + handles),
                              .name_count = b->names,
                              .cwd = cwd,
                              .flags = p->sealed ? VX_STARTUP_SEALED : 0};
    head.name_offset = head.arg_offset + (uint32_t)args;
    head.size = head.name_offset + (uint32_t)names;
    if (tls) {
        head.tls_address = IMAGE_AT + tls->offset;
        head.tls_file_size = tls->file_size;
        head.tls_size = tls->size;
        head.tls_align = tls->align;
    }
    struct staged block;
    enum vx_status status = stage(self, head.size, 0, &block);
    if (status != VX_OK)
        return status;
    char *at = (char *)(uintptr_t)block.here;
    memcpy(at, &head, sizeof head);
    memcpy(at + head.handle_offset, b->handle, handles);
    memcpy(at + head.arg_offset, p->name, first);
    put_strings(at + head.arg_offset + first, p->args, p->arg_count);
    put_strings(at + head.name_offset, b->name, b->names);
    return hand_over(self, &block, b->domain, START_AT, VX_MAP_READ);
}

static enum vx_status start_thread(struct handle domain, uint64_t entry, uint32_t priority,
                                   uint32_t stack_pages)
{
    struct handle stack, sched = {}, thread = {};
    uint64_t at;
    enum vx_status status = vx_mem_create(stack_pages, 0, 0, &stack);
    if (status != VX_OK)
        return status;
    uint64_t length = stack_pages * (uint64_t)PAGE;
    status = vx_map(domain, stack, 0, length, STACK_AT, RW, &at);
    vx_close(&stack);
    if (status == VX_OK)
        status = vx_sched_create(VX_SCHED_TIMESHARE, priority, 2000, 0, 0, &sched);
    if (status == VX_OK)
        status = vx_thread_create(domain, sched, entry, STACK_AT + length, START_AT, 0, &thread,
                                  nullptr);
    if (status == VX_OK)
        status = vx_thread_start(thread);
    if (thread.value)
        vx_close(&thread);
    if (sched.value)
        vx_close(&sched);
    return status;
}

// A program that names an interpreter is ld's to load.
static bool is_dynamic(const void *elf, size_t size)
{
    const uint8_t *p = elf;
    uint64_t table;
    uint16_t count;
    if (size < 64 || memcmp(p, "\177ELF", 4))
        return false;
    memcpy(&table, p + 32, 8);
    memcpy(&count, p + 56, 2);
    for (uint16_t i = 0; i < count && table <= size && (i + 1u) * 56u <= size - table; i++) {
        uint32_t type;
        memcpy(&type, p + table + i * 56u, 4);
        if (type == 3) // PT_INTERP
            return true;
    }
    return false;
}

static uint64_t loader_base(void)
{
    uint64_t r = 0;
    if (vx_random_read(&r, sizeof r) != VX_OK)
        r = 0;
    return LOADER_AT + r % ((LOADER_END - LOADER_AT - IMAGE_LIMIT) / PAGE) * PAGE;
}

// Maps the whole of a file's Memory to read it.
static enum vx_status view_of(struct handle self, const struct vx_image *image, struct file *out)
{
    uint64_t at = 0;
    enum vx_status status =
        vx_map(self, image->memory, 0, (image->size + PAGE - 1) / PAGE * PAGE, 0, VX_MAP_READ, &at);
    *out = (struct file){(const uint8_t *)(uintptr_t)at, image->size, image->memory};
    return status;
}

static void unview(struct handle self, struct file *f)
{
    if (f->bytes)
        vx_unmap(self, (uintptr_t)f->bytes, (f->size + PAGE - 1) / PAGE * PAGE);
    f->bytes = nullptr;
}

// The first entry of the code map: what is mapped from here (the program, or ld,
// which then adds what it loads).
static enum vx_status first_object(struct handle self, struct handle status_page,
                                   const struct elf *elf, uint64_t base, const char *name)
{
    uint64_t at = 0;
    enum vx_status status = vx_map(self, status_page, 0, PAGE, 0, RW, &at);
    if (status != VX_OK)
        return status;
    struct vx_status_page *page = (void *)(uintptr_t)at;
    struct elf_segment seg;
    for (unsigned i = 0; elf_segment(elf, i, &seg); i++) {
        if (!seg.execute || page->object_count == VX_OBJECTS)
            continue;
        struct vx_object *o = &page->object[page->object_count++];
        *o = (struct vx_object){
            .base = base, .offset = seg.offset, .size = seg.size, .file_offset = seg.file_offset};
        for (uint32_t k = 0; k + 1 < VX_OBJECT_NAME && name[k]; k++)
            o->name[k] = name[k];
    }
    return vx_unmap(self, at, PAGE);
}

// The last part of a path: "bin/x" is "x".
static const char *base_name(const char *path)
{
    const char *name = path;
    for (; *path; path++) {
        if (*path == '/')
            name = path + 1;
    }
    return name;
}

enum vx_status vx_note_post(struct handle self, struct handle domain, struct handle status,
                            struct handle notes, const char *text, size_t length)
{
    length = length < VX_NOTE_MAX ? length : VX_NOTE_MAX;
    uint64_t at = 0;
    enum vx_status result = vx_map(self, status, 0, PAGE, 0, RW, &at);
    if (result != VX_OK)
        return result;
    struct vx_status_page *page = (void *)(uintptr_t)at;
    if (notes.value && __atomic_load_n(&page->note_flags, __ATOMIC_SEQ_CST) & VX_NOTES_HANDLED) {
        uint32_t head = __atomic_load_n(&page->note_head, __ATOMIC_RELAXED);
        if (head - __atomic_load_n(&page->note_tail, __ATOMIC_ACQUIRE) >= VX_NOTES) {
            result = VX_WOULD_BLOCK;
        } else {
            char *note = page->note[head % VX_NOTES];
            memcpy(note, text, length);
            note[length] = '\0';
            __atomic_store_n(&page->note_head, head + 1, __ATOMIC_RELEASE);
            result = vx_signal_raise(notes, VX_NOTE_SIGNAL);
        }
    } else {
        memcpy(page->message, text, length);
        page->message[length] = '\0';
        page->length = (uint32_t)length;
        page->noted = 1;
        result = vx_domain_kill(domain, 1);
    }
    vx_unmap(self, at, PAGE);
    return result;
}

bool vx_note_handled(struct handle self, struct handle status)
{
    uint64_t at = 0;
    if (vx_map(self, status, 0, PAGE, 0, VX_MAP_READ, &at) != VX_OK)
        return false;
    const struct vx_status_page *page = (const void *)(uintptr_t)at;
    bool handled = __atomic_load_n(&page->note_flags, __ATOMIC_SEQ_CST) & VX_NOTES_HANDLED;
    vx_unmap(self, at, PAGE);
    return handled;
}

enum vx_status vx_launch(struct handle self, const struct vx_program *p, struct handle *domain,
                         const char **why)
{
    const char *unused;
    why = why ? why : &unused;
    *domain = (struct handle){};
    if (p->status)
        *p->status = (struct handle){};
    if (p->notes)
        *p->notes = (struct handle){};
    *why = "the program";
    if (p->grant_count > VX_LAUNCH_GRANTS || p->ns_count > VX_LAUNCH_NS ||
        p->fd_count > VX_LAUNCH_FDS || (p->notes && !p->status))
        return VX_INVALID;

    // The program's file, and what is loaded from here: the program itself, or
    // ld for a dynamic one.
    struct file whole = {p->elf, p->elf_size, {}}, loader = {};
    const struct vx_image *image = nullptr;
    struct handle made = {}, status_page = {}, notes = {};
    enum vx_status status = VX_OK;
    if (!p->elf) {
        image = p->images && p->image ? vx_images_find(p->images, p->image) : nullptr;
        if (!image)
            return VX_INVALID;
        status = view_of(self, image, &whole);
        if (status != VX_OK)
            return status;
    }
    bool dynamic = is_dynamic(whole.bytes, whole.size);
    struct file from = whole;
    uint64_t base = IMAGE_AT;
    if (dynamic) {
        const struct vx_image *ld =
            p->images ? vx_images_find(p->images, VX_IMAGE_LOADER) : nullptr;
        *why = "the program's image";
        status = ld ? VX_OK : VX_INVALID;
        if (status == VX_OK && !image)
            status = image_of(self, p->images, p->name, p->elf, p->elf_size, &image);
        if (status == VX_OK) {
            *why = "ld";
            status = view_of(self, ld, &loader);
        }
        from = loader;
        base = loader_base();
    } else if (image) {
        from.memory = image->memory;
    } else {
        *why = "the program's code";
        status = make_exec(self, p->elf, p->elf_size, &made);
        from.memory = made;
    }

    struct elf elf;
    struct elf_tls tls = {};
    enum elf_error found = ELF_NO_TLS;
    if (status == VX_OK) {
        *why = "the program";
        status = VX_INVALID;
        if (elf_open(&elf, from.bytes, from.size, MACHINE, IMAGE_LIMIT) == ELF_OK) {
            found = elf_tls(&elf, &tls);
            status = found == ELF_OK || found == ELF_NO_TLS ? VX_OK : VX_INVALID;
        }
    }
    if (status == VX_OK) {
        *why = "domain_create";
        status = vx_domain_create(p->authorities, p->max_priority, p->budget_pages, domain);
    }
    if (status == VX_OK) {
        *why = "loading";
        status = load(self, *domain, &elf, &from, base);
    }
    if (status == VX_OK && p->status) {
        *why = "the status page";
        status = vx_mem_create(1, VX_MEM_EAGER, 0, &status_page);
        if (status == VX_OK) {
            const char *object = dynamic ? "ld" : base_name(p->image ? p->image : p->name);
            status = first_object(self, status_page, &elf, base, object);
        }
        if (status == VX_OK && p->notes)
            status = vx_signal_create(&notes);
    }
    struct block block = {.domain = *domain};
    if (status == VX_OK) {
        *why = "the grants";
        status = grant_all(&block, p, dynamic ? image : nullptr, status_page, notes);
    }
    if (status == VX_OK) {
        *why = "the startup block";
        status = write_block(self, p, &block, found == ELF_OK && !dynamic ? &tls : nullptr);
    }
    if (status == VX_OK && p->status)
        *p->status = status_page;
    if (status == VX_OK && p->notes)
        *p->notes = notes;
    if (status == VX_OK && p->started) {
        *why = "registering";
        status = p->started(p->ctx, *domain);
    }
    if (status == VX_OK) {
        *why = "the first thread";
        status = start_thread(*domain, base + elf.entry, p->priority ? p->priority : PRIORITY,
                              p->stack_pages ? p->stack_pages : STACK_PAGES);
    }
    unview(self, &loader);
    if (!p->elf)
        unview(self, &whole);
    if (made.value)
        vx_close(&made);
    if (status != VX_OK && domain->value) {
        vx_domain_kill(*domain, 0);
        vx_close(domain);
    }
    if (status != VX_OK || !p->status) {
        if (status_page.value)
            vx_close(&status_page);
        if (p->status)
            *p->status = (struct handle){};
    }
    if (status != VX_OK || !p->notes) {
        if (notes.value)
            vx_close(&notes);
        if (p->notes)
            *p->notes = (struct handle){};
    }
    return status;
}

enum vx_status vx_exit_read(struct handle self, struct handle domain, struct handle status,
                            struct vx_exit *out)
{
    *out = (struct vx_exit){};
    struct vx_domain_status end;
    enum vx_status got = vx_domain_info(domain, &end);
    if (got != VX_OK)
        return got;
    if (end.cause == VX_CAUSE_LIVE)
        return VX_WOULD_BLOCK;
    out->code = end.code;
    out->cause = end.cause;
    if (!status.value)
        return VX_OK;
    uint64_t at = 0;
    got = vx_map(self, status, 0, PAGE, 0, VX_MAP_READ, &at);
    if (got != VX_OK)
        return got;
    // The program's to have written: read once, and bounded.
    const volatile struct vx_status_page *page = (const void *)(uintptr_t)at;
    uint32_t length = page->length;
    if (length > VX_EXIT_MESSAGE_MAX)
        length = VX_EXIT_MESSAGE_MAX;
    for (uint32_t i = 0; i < length; i++)
        out->message[i] = page->message[i];
    if (end.cause == VX_CAUSE_KILLED && page->noted)
        out->cause = VX_EXIT_NOTE;
    vx_unmap(self, at, PAGE);
    return VX_OK;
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
