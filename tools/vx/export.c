// SPDX-License-Identifier: BSD-2-Clause
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <unistd.h>
#include <gateconn/gateconn.h>

#include "export.h"
#include "vx.h"

static const char usage[] = "usage: vx export NODE TREE ls|cat|stat [PATH]";

#define MSIZE 8192u

struct export_client {
    int fd;
    struct gc c;
    uint16_t tag;
    size_t have, used; // of the node's 9P bytes, and of them the last reply
    const char *refusal;
    uint8_t in[GW_FRAME_MAX], got[4096];
    uint8_t stream[GW_FRAME_MAX + MSIZE];
    struct ninep_msg reply;
};

static uint64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * GC_SECOND + (uint64_t)t.tv_nsec;
}

static void put(struct export_client *e, const uint8_t *p, size_t n)
{
    while (n) {
        ssize_t k = write(e->fd, p, n);
        if (k < 0 && errno == EINTR)
            continue;
        if (k <= 0)
            die("the connection broke");
        p += k;
        n -= (size_t)k;
    }
}

static void record(struct export_client *e, enum gw_type type, const void *body, size_t n)
{
    static uint8_t out[GW_PREFIX + 1 + MSIZE + CRYPTO_TAG];
    size_t k = gc_send(&e->c, type, body, n, out, sizeof out, now());
    if (!k)
        die("a record could not be sealed");
    put(e, out, k);
}

// Reads from the node until there is an event other than the keeping alive.
static enum gc_event next(struct export_client *e, struct gc_item *item)
{
    static const uint8_t *at;
    static size_t left;
    static int from = -1;
    if (from != e->fd) {
        from = e->fd;
        left = 0;
    }
    uint64_t until = now() + 60 * GC_SECOND;
    for (;;) {
        enum gc_event event = left ? gc_input(&e->c, &at, &left, item) : GC_MORE;
        if (event != GC_MORE)
            return event;
        uint8_t control[GC_CONTROL];
        size_t k = gc_control(&e->c, control, sizeof control, now());
        if (k)
            put(e, control, k);
        const char *why = gc_expired(&e->c, now());
        if (why || now() >= until)
            die("%s", why ? why : "the node does not answer");
        struct pollfd p = {.fd = e->fd, .events = POLLIN};
        if (poll(&p, 1, 100) <= 0)
            continue;
        ssize_t r = read(e->fd, e->got, sizeof e->got);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0) {
            item->why = "closed";
            return GC_CLOSE;
        }
        at = e->got;
        left = (size_t)r;
    }
}

const struct ninep_msg *export_call(struct export_client *e, struct ninep_msg m)
{
    static uint8_t message[MSIZE];
    m.tag = m.type == NINEP_TVERSION ? NINEP_NOTAG : ++e->tag;
    size_t n = ninep_encode(&m, message, sizeof message);
    if (!n)
        die("a message does not fit");
    record(e, GW_DATA, message, n);
    memmove(e->stream, e->stream + e->used, e->have - e->used);
    e->have -= e->used;
    e->used = 0;
    for (;;) {
        int64_t k = ninep_frame(e->stream, e->have, MSIZE);
        if (k < 0)
            die("the node sent what is not 9P");
        if (k) {
            e->used = (size_t)k;
            if (ninep_decode(e->stream, (size_t)k, &e->reply) != NINEP_OK ||
                e->reply.tag != m.tag ||
                (e->reply.type != m.type + 1 && e->reply.type != NINEP_RERROR))
                die("the node sent what is not the reply");
            return &e->reply;
        }
        struct gc_item item;
        enum gc_event event = next(e, &item);
        if (event != GC_DATA || item.length > sizeof e->stream - e->have)
            die("%s", item.why ? item.why : "a record out of place");
        memcpy(e->stream + e->have, item.data, item.length);
        e->have += item.length;
    }
}

static struct ninep_str string(const char *s)
{
    return (struct ninep_str){s, (uint16_t)strlen(s)};
}

void export_close(struct export_client *e)
{
    gc_close(&e->c);
    close(e->fd);
    free(e);
}

struct export_client *export_open(const char *node, const char *tree)
{
    char *address;
    uint8_t node_key[NOISE_KEY], key[NOISE_KEY], ephemeral[NOISE_KEY];
    remote_find(node, &address, node_key);
    signal(SIGPIPE, SIG_IGN);
    struct export_client *e = xalloc(sizeof *e);
    memset(e, 0, sizeof *e);
    e->fd = remote_dial(address);
    remote_key(key);
    remote_random(ephemeral, sizeof ephemeral);
    uint8_t out[GW_PREFIX + NOISE_MESSAGE1];
    gc_host(&e->c, e->in, sizeof e->in, key, node_key, ephemeral, out, now());
    crypto_wipe(key, sizeof key);
    crypto_wipe(ephemeral, sizeof ephemeral);
    put(e, out, sizeof out);
    struct gc_item item;
    if (next(e, &item) != GC_OPEN) {
        fprintf(stderr, "closed with no reply: this key may not be in the node's trust list\n");
        export_close(e);
        return nullptr;
    }
    const char *words[] = {"export", tree};
    uint8_t body[GW_REQUEST_MAX];
    size_t n = gw_request_build(body, sizeof body, words, 2);
    if (!n)
        die("the request is too long");
    record(e, GW_REQUEST, body, n);
    if (next(e, &item) != GC_REPLY || item.status) {
        fprintf(stderr, "%.*s\n", (int)item.length, item.length ? (const char *)item.data : "");
        export_close(e);
        return nullptr;
    }
    const struct ninep_msg *r = export_call(
        e, (struct ninep_msg){
               .type = NINEP_TVERSION, .msize = MSIZE, .version = string(NINEP_VERSION)});
    if (r->type != NINEP_RVERSION || r->msize > MSIZE || r->msize < NINEP_MSIZE_MIN)
        die("the node does not speak 9P2000");
    r = export_call(
        e, (struct ninep_msg){.type = NINEP_TATTACH, .afid = NINEP_NOFID, .uname = string("vx")});
    if (r->type != NINEP_RATTACH)
        die("the node refused the attach");
    return e;
}

bool export_walk(struct export_client *e, uint32_t newfid, const char *path)
{
    struct ninep_msg m = {.type = NINEP_TWALK, .newfid = newfid};
    while (*path) {
        size_t n = strcspn(path, "/");
        if (n) {
            if (m.nwname == NINEP_WALK_MAX || n > UINT16_MAX)
                die("the path is too long");
            m.wname[m.nwname++] = (struct ninep_str){path, (uint16_t)n};
        }
        path += n + (path[n] == '/');
    }
    const struct ninep_msg *r = export_call(e, m);
    if (r->type == NINEP_RWALK && r->nwqid == m.nwname)
        return true;
    if (r->type == NINEP_RERROR)
        fprintf(stderr, "%.*s\n", (int)r->ename.n, r->ename.s);
    else
        fprintf(stderr, "file does not exist\n");
    return false;
}

static void print_entry(const struct ninep_stat *s)
{
    printf("%c %10llu ", s->mode & NINEP_DMDIR ? 'd' : '-', (unsigned long long)s->length);
    // The name is the node's: nothing of it may steer the terminal.
    for (unsigned i = 0; i < s->name.n; i++) {
        unsigned char c = (unsigned char)s->name.s[i];
        putchar(c < 0x20 || c == 0x7f ? '?' : c);
    }
    putchar('\n');
}

static int failed(const struct ninep_msg *r)
{
    fprintf(stderr, "%.*s\n", (int)r->ename.n, r->ename.s);
    return 1;
}

// ls of a directory and cat of a file are both reads to the end.
static int read_all(struct export_client *e, bool list)
{
    const struct ninep_msg *r =
        export_call(e, (struct ninep_msg){.type = NINEP_TOPEN, .fid = 1, .mode = NINEP_OREAD});
    if (r->type == NINEP_RERROR)
        return failed(r);
    uint64_t offset = 0;
    // A stream that is written as fast as it is read would not end: 16 MiB.
    while (offset < (16u << 20)) {
        r = export_call(
            e, (struct ninep_msg){
                   .type = NINEP_TREAD, .fid = 1, .offset = offset, .count = MSIZE - NINEP_IOHDR});
        if (r->type == NINEP_RERROR)
            return failed(r);
        if (!r->count)
            return 0;
        offset += r->count;
        if (!list) {
            fwrite(r->data, 1, r->count, stdout);
            continue;
        }
        for (size_t at = 0; at < r->count;) {
            struct ninep_stat s;
            size_t n = ninep_stat_decode(r->data + at, r->count - at, &s);
            if (!n)
                die("the node sent what is not a directory");
            print_entry(&s);
            at += n;
        }
    }
    return 0;
}

int export_command(int argc, char **argv)
{
    if (argc < 4 || argc > 5)
        die("%s", usage);
    const char *what = argv[3], *path = argc == 5 ? argv[4] : "";
    bool ls = !strcmp(what, "ls"), cat = !strcmp(what, "cat"), st = !strcmp(what, "stat");
    if (!ls && !cat && !st)
        die("%s", usage);
    struct export_client *e = export_open(argv[1], argv[2]);
    if (!e)
        return 1;
    int status = 1;
    if (export_walk(e, 1, path)) {
        const struct ninep_msg *r =
            export_call(e, (struct ninep_msg){.type = NINEP_TSTAT, .fid = 1});
        if (r->type == NINEP_RERROR) {
            status = failed(r);
        } else {
            bool dir = r->stat.mode & NINEP_DMDIR;
            if (st || (ls && !dir)) {
                print_entry(&r->stat);
                status = 0;
            } else if (cat && dir) {
                fprintf(stderr, "file is a directory\n");
            } else {
                status = read_all(e, ls);
            }
        }
    }
    export_close(e);
    return status;
}
