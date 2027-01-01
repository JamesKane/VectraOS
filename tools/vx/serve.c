// SPDX-License-Identifier: BSD-2-Clause
// Read-only: no message changes a file. A name never leaves the directory: each
// component is opened from the one before without following a link, ".." is
// worked out on the path, and only directories and plain files are there at all.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include <netinet/in.h>
#include <gateconn/gateconn.h>
#include <ninep/ninep.h>

#include "remote.h"
#include "serve.h"
#include "vx.h"

#define MSIZE 8192u
#define FIDS 64
#define PATH_BYTES 1024
#define CHILDREN 8 // connections at once

struct fid {
    bool used, open;
    uint32_t id;
    char path[PATH_BYTES]; // from the served directory, "" for itself
    // Of a directory being read: where the next read starts.
    uint64_t offset;
    size_t entry;
};

struct peer {
    int fd, root;
    struct gc c;
    uint32_t msize;
    const char *drop_on, *dropped; // dropped: made when drop_on has struck
    struct fid fid[FIDS];
    size_t have;
    uint8_t in[GW_FRAME_MAX], stream[GW_FRAME_MAX + MSIZE];
};

static uint64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * GC_SECOND + (uint64_t)t.tv_nsec;
}

// ---- the directory ----

// Opens a path below root, following no link. -1: it is not there.
static int open_below(int root, const char *path)
{
    int at = dup(root);
    while (at >= 0 && *path) {
        size_t n = strcspn(path, "/");
        char name[256];
        if (n >= sizeof name) {
            close(at);
            return -1;
        }
        memcpy(name, path, n);
        name[n] = '\0';
        path += n + (path[n] == '/');
        int next = openat(at, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (*path ? O_DIRECTORY : 0));
        close(at);
        at = next;
    }
    return at;
}

// What is at a path: a directory or a plain file, and nothing else.
static bool look(int root, const char *path, struct stat *out)
{
    int fd = open_below(root, path);
    bool ok = fd >= 0 && !fstat(fd, out) && (S_ISDIR(out->st_mode) || S_ISREG(out->st_mode));
    if (fd >= 0)
        close(fd);
    return ok;
}

static struct ninep_str string(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

static struct ninep_qid qid_of(const struct stat *s)
{
    return (struct ninep_qid){S_ISDIR(s->st_mode) ? NINEP_QTDIR : 0, 0, (uint64_t)s->st_ino};
}

static struct ninep_stat stat_of(const struct stat *s, const char *name)
{
    bool dir = S_ISDIR(s->st_mode);
    return (struct ninep_stat){.qid = qid_of(s),
                               .mode = dir ? NINEP_DMDIR | 0775u : 0664u,
                               .atime = (uint32_t)s->st_mtime,
                               .mtime = (uint32_t)s->st_mtime,
                               .length = dir ? 0 : (uint64_t)s->st_size,
                               .name = string(name),
                               .uid = string("none"),
                               .gid = string("none"),
                               .muid = string("none")};
}

static int by_name(const struct dirent **a, const struct dirent **b)
{
    return strcmp((*a)->d_name, (*b)->d_name);
}

static int named(const struct dirent *d)
{
    return strcmp(d->d_name, ".") && strcmp(d->d_name, "..");
}

// Whole entries from the fid's place, at most `most` bytes.
static size_t list(struct peer *p, struct fid *f, uint8_t *out, size_t most)
{
    int fd = open_below(p->root, f->path);
    if (fd < 0)
        return 0;
    struct dirent **names = nullptr;
    // scandirat is not everywhere: the directory is reached by its descriptor.
    int here = open(".", O_RDONLY);
    int count = here >= 0 && !fchdir(fd) ? scandir(".", &names, named, by_name) : -1;
    size_t used = 0;
    for (int i = (int)f->entry; i < count; i++) {
        struct stat s;
        if (!fstatat(fd, names[i]->d_name, &s, AT_SYMLINK_NOFOLLOW) &&
            (S_ISDIR(s.st_mode) || S_ISREG(s.st_mode)) && strlen(names[i]->d_name) <= 255) {
            struct ninep_stat entry = stat_of(&s, names[i]->d_name);
            size_t n = ninep_stat_encode(&entry, out + used, most - used);
            if (!n)
                break;
            used += n;
        }
        f->entry = (size_t)i + 1;
    }
    for (int i = 0; i < count; i++)
        free(names[i]);
    free(names);
    if (here >= 0) {
        if (fchdir(here))
            die("cannot return to the working directory");
        close(here);
    }
    close(fd);
    return used;
}

// ---- 9P ----

static struct fid *find(struct peer *p, uint32_t id)
{
    for (unsigned i = 0; i < FIDS; i++) {
        if (p->fid[i].used && p->fid[i].id == id)
            return &p->fid[i];
    }
    return nullptr;
}

static struct fid *spare(struct peer *p)
{
    for (unsigned i = 0; i < FIDS; i++) {
        if (!p->fid[i].used)
            return &p->fid[i];
    }
    return nullptr;
}

static const char *walk(struct peer *p, const struct ninep_msg *m, struct ninep_msg *r)
{
    struct fid *f = find(p, m->fid);
    if (!f || f->open || (m->newfid != m->fid && find(p, m->newfid)))
        return "bad fid";
    char path[PATH_BYTES];
    memcpy(path, f->path, sizeof path);
    size_t n = strlen(path);
    struct stat s;
    for (unsigned i = 0; i < m->nwname; i++) {
        struct ninep_str name = m->wname[i];
        bool up = name.n == 2 && !memcmp(name.s, "..", 2);
        bool bad = !name.n || name.n > 255 || (name.n == 1 && name.s[0] == '.') ||
                   memchr(name.s, '/', name.n) || n + 1 + name.n >= sizeof path;
        if (up) {
            while (n && path[n - 1] != '/')
                n--;
            n -= n != 0;
        } else if (!bad) {
            if (n)
                path[n++] = '/';
            memcpy(path + n, name.s, name.n);
            n += name.n;
        }
        path[n] = '\0';
        if (bad || !look(p->root, path, &s))
            return i ? nullptr : "file does not exist"; // part of the way: no fid
        r->wqid[r->nwqid++] = qid_of(&s);
    }
    struct fid *to = m->newfid == m->fid ? f : spare(p);
    if (!to)
        return "no space left on device";
    *to = (struct fid){.used = true, .id = m->newfid};
    memcpy(to->path, path, n + 1);
    return nullptr;
}

// The reply to one message into r, or why it is refused. `data` has MSIZE bytes
// for what a read gives. False in *keep: the connection is dropped.
static const char *serve(struct peer *p, const struct ninep_msg *m, struct ninep_msg *r,
                         uint8_t *data, bool *keep)
{
    struct stat s;
    struct fid *f;
    switch (m->type) {
    case NINEP_TVERSION:
        memset(p->fid, 0, sizeof p->fid);
        p->msize = m->msize < MSIZE ? m->msize : MSIZE;
        if (p->msize < NINEP_MSIZE_MIN)
            return "bad argument";
        r->msize = p->msize;
        r->version = string(NINEP_VERSION);
        return nullptr;
    case NINEP_TATTACH:
        f = spare(p);
        if (m->aname.n || find(p, m->fid) || !f || !look(p->root, "", &s))
            return "permission denied";
        *f = (struct fid){.used = true, .id = m->fid};
        r->qid = qid_of(&s);
        return nullptr;
    case NINEP_TFLUSH:
        return nullptr;
    case NINEP_TWALK:
        return walk(p, m, r);
    default:
        break;
    }
    f = find(p, m->fid);
    if (!f)
        return "unknown fid";
    switch (m->type) {
    case NINEP_TCLUNK:
        f->used = false;
        return nullptr;
    case NINEP_TSTAT: {
        if (!look(p->root, f->path, &s))
            return "file does not exist";
        const char *slash = strrchr(f->path, '/');
        r->stat = stat_of(&s, !*f->path ? "/" : slash ? slash + 1 : f->path);
        return nullptr;
    }
    case NINEP_TOPEN:
        if (f->open || m->mode != NINEP_OREAD)
            return "read only file system";
        if (!look(p->root, f->path, &s))
            return "file does not exist";
        f->open = true;
        r->qid = qid_of(&s);
        r->iounit = p->msize - NINEP_IOHDR;
        return nullptr;
    case NINEP_TREAD: {
        if (!f->open || !look(p->root, f->path, &s))
            return "file does not exist";
        const char *slash = strrchr(f->path, '/');
        if (p->drop_on && !strcmp(slash ? slash + 1 : f->path, p->drop_on)) {
            if (p->dropped)
                write_file(p->dropped, "", 0); // before the node can dial again
            *keep = false;
            return nullptr;
        }
        uint32_t most = p->msize - NINEP_IOHDR, count = m->count < most ? m->count : most;
        r->data = data;
        if (S_ISDIR(s.st_mode)) {
            if (!m->offset)
                f->offset = f->entry = 0;
            else if (m->offset != f->offset)
                return "bad argument";
            r->count = (uint32_t)list(p, f, data, count);
            f->offset += r->count;
            return nullptr;
        }
        int fd = open_below(p->root, f->path);
        ssize_t got = fd >= 0 ? pread(fd, data, count, (off_t)m->offset) : -1;
        if (fd >= 0)
            close(fd);
        if (got < 0)
            return "i/o error";
        r->count = (uint32_t)got;
        return nullptr;
    }
    default:
        return "read only file system";
    }
}

// ---- the connection ----

static bool put(int fd, const uint8_t *bytes, size_t n)
{
    while (n) {
        ssize_t k = write(fd, bytes, n);
        if (k < 0 && errno == EINTR)
            continue;
        if (k <= 0)
            return false;
        bytes += k;
        n -= (size_t)k;
    }
    return true;
}

static bool record(struct peer *p, enum gw_type type, const void *body, size_t n)
{
    static uint8_t out[GW_PREFIX + 1 + MSIZE + CRYPTO_TAG];
    size_t k = gc_send(&p->c, type, body, n, out, sizeof out, now());
    return k && put(p->fd, out, k);
}

// The 9P messages that have come, each answered. False: the connection is over.
static bool served(struct peer *p)
{
    static uint8_t data[MSIZE], out[MSIZE];
    for (;;) {
        int64_t n = ninep_frame(p->stream, p->have, MSIZE);
        if (n <= 0)
            return !n;
        struct ninep_msg m, r = {};
        if (ninep_decode(p->stream, (size_t)n, &m) != NINEP_OK || m.type & 1 ||
            (!p->msize && m.type != NINEP_TVERSION))
            return false;
        bool keep = true;
        const char *why = serve(p, &m, &r, data, &keep);
        if (!keep)
            return false;
        r.tag = m.tag;
        r.type = (uint8_t)(m.type + 1);
        if (why) {
            r.type = NINEP_RERROR;
            r.ename = string(why);
        }
        size_t k = ninep_encode(&r, out, p->msize ? p->msize : NINEP_MSIZE_MIN);
        if (!k || !record(p, GW_DATA, out, k))
            return false;
        p->have -= (size_t)n;
        memmove(p->stream, p->stream + n, p->have);
    }
}

// The handshake, as responder. False: not the node.
static bool accept_node(struct peer *p, const uint8_t *message1, const uint8_t node[NOISE_KEY])
{
    uint8_t key[NOISE_KEY], ephemeral[NOISE_KEY], message2[NOISE_MESSAGE2];
    uint8_t out[GW_PREFIX + NOISE_MESSAGE2];
    struct noise hs;
    struct noise_transport keys;
    size_t payload = 0;
    remote_key(key);
    remote_random(ephemeral, sizeof ephemeral);
    noise_responder(&hs, GW_PROLOGUE, GW_PROLOGUE_LENGTH, key);
    crypto_wipe(key, sizeof key);
    bool ok = noise_read1(&hs, message1, NOISE_MESSAGE1, nullptr, 0, &payload) &&
              !memcmp(noise_remote_static(&hs), node, NOISE_KEY) &&
              noise_write2(&hs, ephemeral, nullptr, 0, message2) && noise_split(&hs, &keys);
    crypto_wipe(ephemeral, sizeof ephemeral);
    noise_wipe(&hs);
    if (!ok)
        return false;
    gc_accept(&p->c, message2, &keys, out, now());
    crypto_wipe(&keys, sizeof keys);
    return put(p->fd, out, sizeof out);
}

static bool request(struct peer *p, const struct gc_item *item)
{
    struct gw_request r;
    if (!gw_request_parse(&r, item->data, item->length) || r.count != 2 ||
        strcmp(r.word[0], "export"))
        return false;
    uint8_t reply[16];
    size_t n = gw_reply_build(reply, sizeof reply, 0, "", 0);
    if (!record(p, GW_REPLY, reply, n))
        return false;
    printf("vx: serve: the node reads %s\n", p->drop_on ? "the test's tree" : "the tree");
    fflush(stdout);
    return true;
}

static void converse(int fd, int root, const uint8_t node[NOISE_KEY], const char *drop_on,
                     const char *dropped)
{
    struct peer *p = xalloc(sizeof *p);
    memset(p, 0, sizeof *p);
    p->fd = fd;
    p->root = root;
    p->drop_on = drop_on;
    p->dropped = dropped;
    gc_node(&p->c, p->in, sizeof p->in, now());
    for (;;) {
        uint8_t got[4096], control[GC_CONTROL];
        size_t k = gc_control(&p->c, control, sizeof control, now());
        if ((k && !put(fd, control, k)) || gc_expired(&p->c, now()))
            break;
        struct pollfd wait = {.fd = fd, .events = POLLIN};
        if (poll(&wait, 1, 200) <= 0)
            continue;
        ssize_t r = read(fd, got, sizeof got);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            break;
        const uint8_t *at = got;
        size_t left = (size_t)r;
        bool over = false;
        while (!over) {
            struct gc_item item;
            enum gc_event event = gc_input(&p->c, &at, &left, &item);
            if (event == GC_MORE)
                break;
            switch (event) {
            case GC_MESSAGE1:
                over = !accept_node(p, item.data, node);
                break;
            case GC_REQUEST:
                over = !request(p, &item);
                break;
            case GC_DATA:
                over = item.length > sizeof p->stream - p->have;
                if (!over) {
                    memcpy(p->stream + p->have, item.data, item.length);
                    p->have += item.length;
                    over = !served(p);
                }
                break;
            default:
                over = true;
            }
        }
        if (over)
            break;
    }
    gc_close(&p->c);
    free(p);
}

int serve_listen(const char *address, uint16_t *port)
{
    struct addrinfo hints = {.ai_socktype = SOCK_STREAM, .ai_flags = AI_PASSIVE}, *found;
    int error = getaddrinfo(address ? address : "127.0.0.1", fmt("%u", *port), &hints, &found);
    if (error)
        die("%s: %s", address ? address : "127.0.0.1", gai_strerror(error));
    int fd = socket(found->ai_family, found->ai_socktype, found->ai_protocol), on = 1;
    if (fd < 0 || setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) ||
        bind(fd, found->ai_addr, found->ai_addrlen) || listen(fd, 8))
        die("cannot listen on port %u: %s", *port, strerror(errno));
    freeaddrinfo(found);
    struct sockaddr_storage bound;
    socklen_t length = sizeof bound;
    if (getsockname(fd, (struct sockaddr *)&bound, &length))
        die("cannot tell the port");
    *port = ntohs(bound.ss_family == AF_INET6 ? ((struct sockaddr_in6 *)&bound)->sin6_port
                                              : ((struct sockaddr_in *)&bound)->sin_port);
    return fd;
}

void serve_run(int listener, const uint8_t node[NOISE_KEY], const char *dir, const char *drop_on,
               const char *release)
{
    const char *dropped = release ? fmt("%s.dropped", release) : nullptr;
    signal(SIGPIPE, SIG_IGN);
    int root = open(dir, O_RDONLY | O_DIRECTORY);
    if (root < 0)
        die("%s: %s", dir, strerror(errno));
    // Each connection in a process of its own: one that hangs holds no other.
    unsigned children = 0;
    for (;;) {
        while (children && waitpid(-1, nullptr, children < CHILDREN ? WNOHANG : 0) > 0)
            children--;
        int fd = accept(listener, nullptr, nullptr);
        if (fd < 0)
            continue;
        while (dropped && !access(dropped, F_OK) && access(release, F_OK))
            usleep(10000);
        int pid = fork();
        if (!pid) {
            close(listener);
            converse(fd, root, node, drop_on, dropped);
            _exit(0);
        }
        children += pid > 0;
        close(fd);
    }
}

int serve_command(int argc, char **argv)
{
    if (argc != 4)
        die("usage: vx serve NODE DIR [ADDRESS:]PORT");
    char *where, *colon;
    uint8_t node[NOISE_KEY], public[NOISE_KEY];
    remote_find(argv[1], &where, node);
    char *at = fmt("%s", argv[3]);
    colon = strrchr(at, ':');
    const char *address = nullptr, *digits = at;
    if (colon) {
        *colon = '\0';
        address = at;
        digits = colon + 1;
        size_t n = strlen(at);
        if (n > 1 && at[0] == '[' && at[n - 1] == ']')
            at[n - 1] = '\0', address = at + 1;
    }
    char *end;
    unsigned long number = strtoul(digits, &end, 10);
    if (!*digits || *end || number > UINT16_MAX)
        die("%s is not a port", digits);
    uint16_t port = (uint16_t)number;
    int listener = serve_listen(address, &port);
    remote_host_public(public);
    char hex[2 * NOISE_KEY];
    gw_key_format(public, hex);
    printf("vx: serving %s to %s on port %u; this host's key is %.*s\n", argv[2], argv[1], port,
           2 * NOISE_KEY, hex);
    fflush(stdout);
    serve_run(listener, node, argv[2], nullptr, nullptr);
}
