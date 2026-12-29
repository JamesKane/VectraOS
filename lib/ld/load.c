// SPDX-License-Identifier: BSD-2-Clause
// Loading, binding and unloading images (system §11.2 to §11.4, §11.8). Loading
// at start and dlopen are the same code.
//
// Order: every image of a load is mapped read-only and checked, then mapped and
// bound, and only then does any of their code run. A refused load is unmapped
// whole. The lock covers the list; initializers and finalizers run without it.
#include <rt/format.h>
#include <rt/panic.h>
#include <rt/string.h>
#include "ld.h"

// Images go at a random place in this range, with a page unmapped around each.
#define LIBRARIES_AT UINT64_C(0x1000000000)
#define LIBRARIES_END UINT64_C(0x1800000000)
#define IMAGE_LIMIT (UINT64_C(256) << 20)
enum { TRIES = 32 };

static struct {
    struct handle self;
    struct vx_mutex lock;
    struct image image[IMAGES_MAX];
    const struct source *sources;
    unsigned source_count;
    const struct source *program;
    struct vx_status_page *page; // for the code map, or null
} ld;

// The code this process has mapped, for crash records (system §7.3): every
// image's executable segments, after the launching side's entry for ld. Under
// the lock.
static void publish(void)
{
    struct vx_status_page *page = ld.page;
    if (!page)
        return;
    uint32_t n = 1;
    uint64_t private_bytes = 0;
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        const struct image *m = &ld.image[i];
        if (atomic_load(&m->state) == IMAGE_FREE || !m->base)
            continue;
        const char *name = m->path;
        for (const char *c = m->path; *c; c++) {
            if (*c == '/')
                name = c + 1;
        }
        for (unsigned k = 0; k < m->elf.segment_count; k++) {
            const struct elf_load_segment *s = &m->elf.segment[k];
            if (s->write)
                private_bytes += (s->memory_size + PAGE - 1) / PAGE * PAGE;
            if (!s->execute || n == VX_OBJECTS)
                continue;
            struct vx_object *o = &page->object[n++];
            *o = (struct vx_object){.base = m->base,
                                    .offset = s->address,
                                    .size = s->memory_size,
                                    .file_offset = s->offset};
            for (unsigned c = 0; c + 1 < VX_OBJECT_NAME && name[c]; c++)
                o->name[c] = name[c];
        }
    }
    page->object_count = n;
    page->private_bytes = private_bytes;
}

static int compare(const char *a, const char *b)
{
    while (*a && *a == *b)
        a++, b++;
    return *a != *b;
}

struct failure {
    enum vx_ld_refusal reason;
    char *text;
    size_t size;
};

struct load {
    struct image *image[IMAGES_MAX]; // new in this load, in the order found
    unsigned count;
    bool start;
    struct failure failure;
};

[[gnu::format(printf, 4, 5)]] static bool refuse(struct load *l, enum vx_ld_refusal reason,
                                                 const struct image *m, const char *fmt, ...)
{
    char why[ERROR_MAX];
    va_list ap;
    va_start(ap, fmt);
    vx_vsnprintf(why, sizeof why, fmt, ap);
    va_end(ap);
    l->failure.reason = reason;
    vx_snprintf(l->failure.text, l->failure.size, "%s: %s", m ? m->path : "?", why);
    ld_log("ld: refused %s", l->failure.text);
    return false;
}

static bool refuse_missing(struct load *l, const char *path, const char *why)
{
    l->failure.reason = VX_LD_MISSING;
    vx_snprintf(l->failure.text, l->failure.size, "%s: %s", path, why);
    ld_log("ld: refused %s", l->failure.text);
    return false;
}

static unsigned slot_of(const struct image *m)
{
    return (unsigned)(m - ld.image);
}

static bool visible(const struct image *m)
{
    uint32_t state = atomic_load(&m->state);
    return state != IMAGE_FREE && state != IMAGE_CLOSING;
}

static struct image *find(const char *path)
{
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        if (visible(&ld.image[i]) && !compare(ld.image[i].path, path))
            return &ld.image[i];
    }
    return nullptr;
}

static void discard(struct image *m)
{
    if (m->base) {
        for (unsigned i = 0; i < m->elf.segment_count; i++) {
            const struct elf_load_segment *s = &m->elf.segment[i];
            // Unmapped where it was never mapped is allowed.
            vx_unmap(ld.self, m->base + s->address, (s->memory_size + PAGE - 1) / PAGE * PAGE);
        }
    }
    if (m->view)
        vx_unmap(ld.self, (uintptr_t)m->view, m->view_size);
    m->base = 0;
    m->view = nullptr;
    m->opens = 0;
    m->pinned = false;
    atomic_store(&m->owner, 0);
    atomic_store(&m->state, IMAGE_FREE);
}

static bool hex16(const char *s, uint64_t *out)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < 16; i++) {
        char c = s[i];
        unsigned d = c >= '0' && c <= '9'   ? (unsigned)(c - '0')
                     : c >= 'a' && c <= 'f' ? (unsigned)(c - 'a' + 10)
                                            : 16;
        if (d == 16)
            return false;
        v = v << 4 | d;
    }
    *out = v;
    return !s[16];
}

// Maps a file read-only and checks all it says about itself.
static struct image *open_image(struct load *l, const char *path, const struct source *source)
{
    struct image *m = nullptr;
    for (unsigned i = 0; i < IMAGES_MAX && !m; i++) {
        if (atomic_load(&ld.image[i].state) == IMAGE_FREE)
            m = &ld.image[i];
    }
    if (!m || strlen(path) >= sizeof m->path) {
        refuse_missing(l, path, "too many images, or too long a name");
        return nullptr;
    }
    memcpy(m->path, path, strlen(path) + 1);
    m->memory = source->memory;
    atomic_store(&m->state, IMAGE_CHECKING);
    l->image[l->count++] = m;

    struct vx_info_result info;
    uint64_t at = 0;
    if (vx_info(source->memory, &info) != VX_OK || !info.a || info.a > IMAGE_LIMIT / PAGE ||
        vx_map(ld.self, source->memory, 0, info.a * PAGE, 0, VX_MAP_READ, &at) != VX_OK) {
        refuse(l, VX_LD_MEMORY, m, "cannot be mapped");
        return nullptr;
    }
    m->view = (const uint8_t *)(uintptr_t)at;
    m->view_size = info.a * PAGE;

    enum elf_error error = elf_image_open(&m->elf, m->view, m->view_size, MACHINE, IMAGE_LIMIT);
    if (error) {
        enum vx_ld_refusal reason = error == ELF_WRONG_MACHINE     ? VX_LD_ARCH
                                    : error == ELF_WRITABLE_CODE   ? VX_LD_WX
                                    : error == ELF_TEXT_RELOCATION ? VX_LD_TEXTREL
                                    : error == ELF_BAD_RELOCATION || error == ELF_COPY_RELOCATION ||
                                            error == ELF_IFUNC || error == ELF_TLS_MODULE_RELOCATION
                                        ? VX_LD_RELOCATION
                                        : VX_LD_FORMAT;
        refuse(l, reason, m, "%s (type %u)", elf_error_text(error), m->elf.refused_type);
        return nullptr;
    }
    if (compare(m->elf.stamp_arch, ARCH_NAME)) {
        refuse(l, VX_LD_ARCH, m, "built for %s", m->elf.stamp_arch);
        return nullptr;
    }
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t stamp;
    if (!hex16(m->elf.stamp, &stamp) || stamp != support->abi_stamp) {
        refuse(l, VX_LD_STAMP, m, "built for another kernel interface (%s)", m->elf.stamp);
        return nullptr;
    }
    return m;
}

// The name a DT_NEEDED entry must be declared under: "lib<name>.so".
static bool is_library_of(const char *file, const char *name)
{
    size_t n = strlen(name);
    return strlen(file) == n + 6 && !memcmp(file, "lib", 3) && !memcmp(file + 3, name, n) &&
           !memcmp(file + 3 + n, ".so", 3);
}

// Every image `root` needs, found or opened. l->image grows while it is walked.
static bool open_needed(struct load *l)
{
    for (unsigned i = 0; i < l->count; i++) {
        struct image *m = l->image[i];
        for (uint32_t k = 0; k < m->elf.needed_count; k++) {
            const char *file = elf_needed(&m->elf, k);
            char path[PATH_MAX_LENGTH];
            if (strlen(file) + 5 > sizeof path)
                return refuse(l, VX_LD_MISSING, m, "too long a library name");
            vx_snprintf(path, sizeof path, "lib/%s", file);
            struct image *d = find(path);
            if (!d) {
                const struct source *s = nullptr;
                for (unsigned j = 0; j < ld.source_count && !s; j++) {
                    if (!compare(ld.sources[j].path, path))
                        s = &ld.sources[j];
                }
                if (!s)
                    return refuse(l, VX_LD_MISSING, m, "needs %s, which is not there", path);
                if (!(d = open_image(l, path, s)))
                    return false;
            }
            m->needed[k] = d;
        }
    }
    return true;
}

// The image among `m`, what it needs and the program that exports the name.
static struct image *provider(struct image *m, const char *name, uint32_t *index)
{
    struct image *queue[IMAGES_MAX + 1];
    bool seen[IMAGES_MAX] = {};
    unsigned count = 0;
    queue[count++] = m;
    seen[slot_of(m)] = true;
    for (unsigned at = 0; at < count; at++) {
        struct image *d = queue[at];
        if ((*index = elf_export(&d->elf, name)))
            return d;
        for (uint32_t k = 0; k < d->elf.needed_count; k++) {
            if (!seen[slot_of(d->needed[k])]) {
                seen[slot_of(d->needed[k])] = true;
                queue[count++] = d->needed[k];
            }
        }
    }
    struct image *program = &ld.image[0];
    if (!seen[0] && visible(program) && (*index = elf_export(&program->elf, name)))
        return program;
    return nullptr;
}

// §11.4: each library an image was built against carries the hash it was built
// against. A provider is any image: a library, or the program for its plugins.
static bool check_interfaces(struct load *l, struct image *m)
{
    uint64_t at = 0;
    const char *name;
    const uint8_t *hash;
    while (elf_interface(&m->elf, true, &at, &name, &hash)) {
        bool found = false;
        for (unsigned i = 0; i < IMAGES_MAX; i++) {
            struct image *d = &ld.image[i];
            if (d == m || !visible(d))
                continue;
            uint64_t from = 0;
            const char *theirs;
            const uint8_t *carried;
            while (elf_interface(&d->elf, false, &from, &theirs, &carried)) {
                if (compare(theirs, name))
                    continue;
                if (memcmp(carried, hash, ELF_HASH_SIZE))
                    return refuse(l, VX_LD_INTERFACE, m,
                                  "built against another interface of %s than %s has", name,
                                  d->path);
                found = true;
            }
        }
        if (!found)
            return refuse(l, VX_LD_INTERFACE, m, "nothing loaded carries the interface of %s",
                          name);
    }
    // A library it needs is one it was built against.
    for (uint32_t k = 0; k < m->elf.needed_count; k++) {
        const char *file = elf_needed(&m->elf, k);
        uint64_t from = 0;
        bool listed = false;
        while (!listed && elf_interface(&m->elf, true, &from, &name, &hash))
            listed = is_library_of(file, name);
        if (!listed)
            return refuse(l, VX_LD_INTERFACE, m, "no interface hash for %s", file);
    }
    return true;
}

// Each exported name is defined by one image, and each import by one it needs.
static bool check_symbols(struct load *l, struct image *m)
{
    for (uint32_t i = 1; i < m->elf.symbol_count; i++) {
        struct elf_symbol s;
        elf_symbol(&m->elf, i, &s);
        if (s.exported) {
            for (unsigned k = 0; k < IMAGES_MAX; k++) {
                struct image *d = &ld.image[k];
                if (d != m && visible(d) && elf_export(&d->elf, s.name))
                    return refuse(l, VX_LD_DUPLICATE, m, "exports %s, as %s does", s.name, d->path);
            }
        }
        if (s.defined || !*s.name)
            continue;
        uint32_t index;
        struct image *d = provider(m, s.name, &index);
        if (!d) {
            if (s.weak && !s.tls)
                continue;
            return refuse(l, VX_LD_SYMBOL, m, "nothing it needs exports %s", s.name);
        }
        struct elf_symbol theirs;
        elf_symbol(&d->elf, index, &theirs);
        if (theirs.tls != s.tls)
            return refuse(l, VX_LD_SYMBOL, m, "%s is thread-local on one side only", s.name);
    }
    return true;
}

// What a relocation's symbol is: the image that defines it, and its value
// there. Null for a weak symbol nothing defines.
static struct image *target_of(struct image *m, uint32_t symbol, uint64_t *value)
{
    *value = 0;
    if (!symbol)
        return m;
    struct elf_symbol s;
    elf_symbol(&m->elf, symbol, &s);
    if (s.defined) {
        *value = s.value;
        return m;
    }
    uint32_t index;
    struct image *d = provider(m, s.name, &index);
    if (d) {
        elf_symbol(&d->elf, index, &s);
        *value = s.value;
    }
    return d;
}

// A thread-local relocation has an image to be of, and a library opened later
// has no place in the static area.
static bool check_tls(struct load *l, struct image *m)
{
    for (uint32_t i = 0; i < m->elf.rela_count + m->elf.jmprel_count; i++) {
        struct elf_reloc r;
        elf_reloc(&m->elf, i, &r);
        if (r.kind != ELF_RELOC_TPREL && r.kind != ELF_RELOC_TLSDESC)
            continue;
        uint64_t value;
        struct image *d = target_of(m, r.symbol, &value);
        // check_symbols passes over a symbol with no name, which nothing has.
        if (!d)
            return refuse(l, VX_LD_SYMBOL, m, "a thread-local symbol nothing defines");
        if (r.kind == ELF_RELOC_TPREL && !l->start && !d->pinned)
            return refuse(l, VX_LD_TLS, m,
                          "uses static TLS, which a library opened later has none of");
    }
    return true;
}

static uint64_t random_base(uint64_t size)
{
    uint64_t r = 0;
    if (vx_random_read(&r, sizeof r) != VX_OK)
        r = 0;
    uint64_t pages = (LIBRARIES_END - LIBRARIES_AT - size) / PAGE - 2;
    return LIBRARIES_AT + PAGE + r % pages * PAGE;
}

// A base with a free page before and after the image.
static bool clear_of_images(const struct image *m, uint64_t base)
{
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        const struct image *d = &ld.image[i];
        if (d != m && atomic_load(&d->state) != IMAGE_FREE && d->base &&
            base < d->base + d->elf.memory_size + PAGE &&
            d->base < base + m->elf.memory_size + PAGE)
            return false;
    }
    return true;
}

static enum vx_status map_segment(struct image *m, uint64_t base, const struct elf_load_segment *s)
{
    uint64_t length = (s->memory_size + PAGE - 1) / PAGE * PAGE, at;
    if (!s->write) {
        if (s->offset > m->view_size || length > m->view_size - s->offset)
            return VX_LIMIT;
        uint32_t access = VX_MAP_READ | (s->execute ? VX_MAP_EXEC : 0);
        return vx_map(ld.self, m->memory, s->offset, length, base + s->address, access, &at);
    }
    struct handle memory;
    enum vx_status status = vx_mem_create(length / PAGE, 0, 0, &memory);
    if (status != VX_OK)
        return status;
    status = vx_map(ld.self, memory, 0, length, base + s->address, VX_MAP_READ | VX_MAP_WRITE, &at);
    vx_close(&memory);
    if (status == VX_OK)
        memcpy((void *)(uintptr_t)at, m->view + s->offset, s->file_size);
    return status;
}

static bool map_image(struct load *l, struct image *m)
{
    for (unsigned try = 0; try < TRIES; try++) {
        uint64_t base = random_base(m->elf.memory_size);
        if (!clear_of_images(m, base))
            continue;
        enum vx_status status = VX_OK;
        unsigned done = 0;
        while (status == VX_OK && done < m->elf.segment_count) {
            status = map_segment(m, base, &m->elf.segment[done]);
            done += status == VX_OK;
        }
        if (status == VX_OK) {
            m->base = base;
            return true;
        }
        while (done--) {
            const struct elf_load_segment *s = &m->elf.segment[done];
            vx_unmap(ld.self, base + s->address, (s->memory_size + PAGE - 1) / PAGE * PAGE);
        }
        // VX_INVALID is an address already taken: somewhere else.
        if (status != VX_INVALID)
            break;
    }
    return refuse(l, VX_LD_MEMORY, m, "cannot be mapped (not executable, or no memory)");
}

static void relocate(struct image *m)
{
    for (uint32_t i = 0; i < m->elf.rela_count + m->elf.jmprel_count; i++) {
        struct elf_reloc r;
        elf_reloc(&m->elf, i, &r);
        uint64_t value, out[2] = {}, size = 8;
        struct image *d = target_of(m, r.symbol, &value);
        switch (r.kind) {
        case ELF_RELOC_RELATIVE:
            out[0] = m->base + r.addend;
            break;
        case ELF_RELOC_SYMBOL:
            out[0] = d ? d->base + value + r.addend : 0;
            break;
        case ELF_RELOC_TPREL:
            out[0] = tls_static_offset(d, value + r.addend);
            break;
        case ELF_RELOC_TLSDESC:
            tls_descriptor(out, d, slot_of(d), value + r.addend);
            size = 16;
            break;
        }
        memcpy((void *)(uintptr_t)(m->base + r.address), out, size);
    }
    if (m->elf.relro_size && vx_protect(ld.self, m->base + m->elf.relro_address, m->elf.relro_size,
                                        VX_MAP_READ) != VX_OK)
        panic("ld: cannot protect %s", m->path);
}

static bool in_code(const struct image *m, uint64_t address)
{
    for (unsigned i = 0; i < m->elf.segment_count; i++) {
        const struct elf_load_segment *s = &m->elf.segment[i];
        if (s->execute && address - m->base >= s->address &&
            address - m->base < s->address + s->memory_size)
            return true;
    }
    return false;
}

static uint64_t array_entry(const struct image *m, uint64_t array, uint32_t i)
{
    uint64_t value;
    memcpy(&value, (const void *)(uintptr_t)(m->base + array + 8ull * i), 8);
    return value;
}

// What will be called is code of the image.
static bool check_arrays(struct load *l, struct image *m)
{
    for (uint32_t i = 0; i < m->elf.init_count; i++) {
        if (!in_code(m, array_entry(m, m->elf.init_array, i)))
            return refuse(l, VX_LD_FORMAT, m, "an initializer is not in its code");
    }
    for (uint32_t i = 0; i < m->elf.fini_count; i++) {
        if (!in_code(m, array_entry(m, m->elf.fini_array, i)))
            return refuse(l, VX_LD_FORMAT, m, "a finalizer is not in its code");
    }
    return true;
}

// Under the lock. All of l, or none of it.
static bool load(struct load *l, const char *path, const struct source *source)
{
    bool ok = open_image(l, path, source) && open_needed(l);
    for (unsigned i = 0; ok && i < l->count; i++)
        ok = check_interfaces(l, l->image[i]) && check_symbols(l, l->image[i]);
    if (ok && l->start) {
        for (unsigned i = 0; i < l->count; i++)
            l->image[i]->pinned = true;
        tls_layout(l->image, l->count);
    }
    for (unsigned i = 0; ok && i < l->count; i++)
        ok = check_tls(l, l->image[i]);
    for (unsigned i = 0; ok && i < l->count; i++)
        ok = map_image(l, l->image[i]);
    for (unsigned i = 0; ok && i < l->count; i++)
        relocate(l->image[i]);
    for (unsigned i = 0; ok && i < l->count; i++)
        ok = check_arrays(l, l->image[i]);
    unsigned added = 0;
    for (; ok && !l->start && added < l->count; added++) {
        struct image *m = l->image[added];
        if (!tls_add(ld.self, slot_of(m), m))
            ok = refuse(l, VX_LD_MEMORY, m, "no memory for its thread-local data");
    }
    if (!ok) {
        for (unsigned i = 0; i < l->count; i++) {
            tls_remove(slot_of(l->image[i]));
            discard(l->image[i]);
        }
        return false;
    }
    for (unsigned i = 0; i < l->count; i++)
        atomic_store(&l->image[i]->state, IMAGE_READY);
    return true;
}

// What `m` needs before it, then `m`.
static void order(struct image *m, struct image **out, unsigned *count, bool *seen)
{
    if (seen[slot_of(m)])
        return;
    seen[slot_of(m)] = true;
    for (uint32_t k = 0; k < m->elf.needed_count; k++)
        order(m->needed[k], out, count, seen);
    out[(*count)++] = m;
}

// Runs the initializers that have not run. No lock is held: one that opens a
// library or waits for a thread that does goes on. A thread that wants an image
// another is initializing waits for that image alone.
static void initialize(struct image *const *images, unsigned count)
{
    uint64_t self = vx_thread_self();
    for (unsigned i = 0; i < count; i++) {
        struct image *m = images[i];
        for (;;) {
            uint32_t state = IMAGE_READY;
            if (atomic_compare_exchange_strong(&m->state, &state, IMAGE_INITIALIZING)) {
                atomic_store(&m->owner, self);
                for (uint32_t k = 0; k < m->elf.init_count; k++)
                    ((void (*)(void))(uintptr_t)array_entry(m, m->elf.init_array, k))();
                atomic_store(&m->owner, 0);
                atomic_store(&m->state, IMAGE_LIVE);
                vx_addr_wake(&m->state, UINT64_MAX, nullptr);
                break;
            }
            // One that opens itself from its own initializer goes on.
            if (state != IMAGE_INITIALIZING || atomic_load(&m->owner) == self)
                break;
            vx_addr_wait(&m->state, IMAGE_INITIALIZING, 0, 0, 0);
        }
    }
}

struct image *load_program(struct handle self, const struct source *program,
                           const struct source *sources, unsigned count,
                           struct vx_status_page *page)
{
    ld.page = page;
    ld.self = self;
    ld.program = program;
    ld.sources = sources;
    ld.source_count = count;
    char text[ERROR_MAX];
    static struct load l;
    l = (struct load){.start = true, .failure = {.text = text, .size = sizeof text}};
    if (!load(&l, program->path, program))
        vx_domain_exit(VX_LD_EXIT | l.failure.reason);
    if (!ld.image[0].elf.program) {
        ld_log("ld: refused %s: not a program", program->path);
        vx_domain_exit(VX_LD_EXIT | VX_LD_FORMAT);
    }
    publish();
    return &ld.image[0];
}

void *load_symbol_of(const char *name)
{
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        uint32_t index;
        if (!visible(&ld.image[i]) || !(index = elf_export(&ld.image[i].elf, name)))
            continue;
        struct elf_symbol s;
        elf_symbol(&ld.image[i].elf, index, &s);
        return in_code(&ld.image[i], ld.image[i].base + s.value)
                   ? (void *)(uintptr_t)(ld.image[i].base + s.value)
                   : nullptr;
    }
    return nullptr;
}

void load_initialize(struct image *root)
{
    struct image *images[IMAGES_MAX];
    bool seen[IMAGES_MAX] = {};
    unsigned count = 0;
    order(root, images, &count, seen);
    initialize(images, count);
}

void *ld_open(const char *name, char *error, size_t size)
{
    while (*name == '/')
        name++;
    bool bare = true;
    for (const char *c = name; *c; c++)
        bare = bare && *c != '/';
    char path[PATH_MAX_LENGTH];
    if (strlen(name) + 5 > sizeof path) {
        vx_snprintf(error, size, "%s: too long a name", name);
        return nullptr;
    }
    vx_snprintf(path, sizeof path, "%s%s", bare ? "lib/" : "", name);

    struct image *images[IMAGES_MAX];
    bool seen[IMAGES_MAX] = {};
    unsigned count = 0;
    vx_mutex_lock(&ld.lock);
    struct image *m = find(path);
    if (!m) {
        // A library the namespace serves as executable: what was handed over.
        const struct source *s = nullptr;
        for (unsigned j = 0; j < ld.source_count && !s; j++) {
            if (!compare(ld.sources[j].path, path))
                s = &ld.sources[j];
        }
        static struct load l; // used under the lock only
        l = (struct load){.failure = {.text = error, .size = size}};
        if (!s)
            vx_snprintf(error, size, "%s: not there", path);
        else if (load(&l, path, s))
            m = l.image[0];
    }
    if (m) {
        m->opens++;
        order(m, images, &count, seen);
        publish();
    }
    vx_mutex_unlock(&ld.lock);
    initialize(images, count);
    return m;
}

static struct image *handle_of(void *library, char *error, size_t size)
{
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        if (&ld.image[i] == library && visible(library) && ld.image[i].opens)
            return &ld.image[i];
    }
    vx_snprintf(error, size, "not an open library");
    return nullptr;
}

void *ld_symbol(void *library, const char *name, char *error, size_t size)
{
    void *found = nullptr;
    vx_mutex_lock(&ld.lock);
    struct image *m = handle_of(library, error, size);
    if (m) {
        // The library, then what it needs.
        struct image *queue[IMAGES_MAX];
        bool seen[IMAGES_MAX] = {};
        unsigned count = 0;
        queue[count++] = m;
        seen[slot_of(m)] = true;
        for (unsigned at = 0; at < count && !found; at++) {
            struct image *d = queue[at];
            uint32_t index = elf_export(&d->elf, name);
            if (index) {
                struct elf_symbol s;
                elf_symbol(&d->elf, index, &s);
                found = s.tls ? tls_address(d, slot_of(d), s.value)
                              : (void *)(uintptr_t)(d->base + s.value);
            }
            for (uint32_t k = 0; k < d->elf.needed_count; k++) {
                if (!seen[slot_of(d->needed[k])]) {
                    seen[slot_of(d->needed[k])] = true;
                    queue[count++] = d->needed[k];
                }
            }
        }
        if (!found)
            vx_snprintf(error, size, "%s: no symbol %s", m->path, name);
    }
    vx_mutex_unlock(&ld.lock);
    return found;
}

// An image nothing holds: not opened, and needed by no image still there.
static struct image *unused(void)
{
    for (unsigned i = 0; i < IMAGES_MAX; i++) {
        struct image *m = &ld.image[i];
        if (atomic_load(&m->state) != IMAGE_LIVE || m->pinned || m->opens)
            continue;
        bool needed = false;
        for (unsigned k = 0; k < IMAGES_MAX && !needed; k++) {
            struct image *d = &ld.image[k];
            if (d == m || atomic_load(&d->state) == IMAGE_FREE)
                continue;
            for (uint32_t n = 0; n < d->elf.needed_count; n++)
                needed = needed || d->needed[n] == m;
        }
        if (!needed)
            return m;
    }
    return nullptr;
}

int ld_close(void *library, char *error, size_t size)
{
    vx_mutex_lock(&ld.lock);
    struct image *m = handle_of(library, error, size);
    if (!m) {
        vx_mutex_unlock(&ld.lock);
        return -1;
    }
    m->opens--;
    // Users before what they need: each pass frees one nothing else needs.
    for (struct image *d; (d = unused());) {
        atomic_store(&d->state, IMAGE_CLOSING);
        vx_mutex_unlock(&ld.lock);
        for (uint32_t k = d->elf.fini_count; k--;)
            ((void (*)(void))(uintptr_t)array_entry(d, d->elf.fini_array, k))();
        vx_mutex_lock(&ld.lock);
        tls_remove(slot_of(d));
        discard(d);
        publish();
    }
    vx_mutex_unlock(&ld.lock);
    return 0;
}
